# Coflat for macOS

[![Platform](https://img.shields.io/badge/platform-macOS%2027%2B%20(Apple%20Silicon)-000000?logo=apple&logoColor=white)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-6.4-F05138?logo=swift&logoColor=white)](#requirements)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A lightweight, native macOS application for the [Coflat](https://github.com/chaoxu/coflat) Pandoc Markdown editor.

Swift and AppKit own windows, document tabs, folders, search, outline navigation, and persistence. System WebKit hosts Coflat's CST-backed Markdown editing surface, while a native AppKit code editor provides source editing and Tree-sitter syntax highlighting.

The built app runs entirely from its `.app` bundle—Bun, Node.js, Pandoc, a local web server, and the source checkout are not required at runtime.

---

## Features

- **Dual Editing Modes for Markdown** — Switch seamlessly between **Coflat** (CST-backed Pandoc Markdown with live inline math, YAML title math, bibliography/CSL citations, and inline image previews) and **Code** (native monospace source editor with Tree-sitter highlighting).
- **Native Source & Plain-Text Editing** — Open `.txt`, `.bib`, configuration files, source code, and extensionless UTF-8 files directly in the native `CodeEditSourceEditor` view with line numbers, bracket pairing, indentation, and bundled Pandoc Markdown Tree-sitter grammars.
- **Native macOS Interface** — Preview-style unified Liquid Glass toolbar with blurred scroll-edge chrome, native document tabs, window drag regions, and automatic Light/Dark appearance.
- **Files & Table of Contents Sidebar** — Toggle between a lazy-loaded project folder explorer and a live Table of Contents (H1/H2 headings powered by Coflat's CST), paired with a native toolbar section selector.
- **Fast Source Search** — Search the active document's full source (including Markdown syntax, YAML metadata, URLs, and LaTeX math) with Match Case and Whole Words options, inline highlighted snippets, and keyboard-first navigation.
- **Lossless Persistence & Crash Recovery** — Preserves UTF-8 BOMs and original LF/CRLF/CR (including mixed) line endings, supports safe-write autosaving and external-edit conflict resolution, and writes background recovery checkpoints for unsaved drafts.
- **Scoped Local Resources** — Resolves relative images, `.bib` bibliographies, and `.csl` style files within the open project folder (or containing directory for standalone files) without loading remote resources.

---

## Requirements

- **Apple Silicon** Mac running **macOS 27.0** or later
- **macOS 27 SDK** with **Swift 6.4** (Apple Command Line Tools are sufficient; full Xcode and a developer signing account are not required)
- **[Bun](https://bun.sh/) 1.4.2+**
- **[Node.js](https://nodejs.org/) 22.12+** (for Vite and TypeScript build tooling)

> [!NOTE]
> Coflat for macOS is a native AppKit/WebKit application and can only be compiled on macOS.

---

## Quick Start

Clone the repository and build the self-contained release app bundle. No submodules, sibling checkouts, or prebuilt editor assets are needed (the first build downloads public npm and Swift package dependencies).

```sh
git clone https://github.com/sxlxc/coflat-app.git
cd coflat-app
bun install --frozen-lockfile
bun run build
open build/Coflat.app
```

`bun run build` runs native Swift compilation, the vendored Coflat + Vite web pipeline, and app icon generation in parallel, then bundles resources, collects third-party license notices, and ad-hoc signs `build/Coflat.app`. You can move `build/Coflat.app` anywhere on your Mac (for example, `/Applications`).

---

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘N` | New Markdown document |
| `⌘O` | Open Markdown or UTF-8 text files |
| `⇧⌘O` | Open project folder |
| `⌘S` / `⇧⌘S` | Save / Save As |
| `⌘W` | Close document or tab |
| `⌘Z` / `⇧⌘Z` | Undo / Redo |
| `⌘F` | Focus native toolbar search field |
| `⌘G` / `⇧⌘G` | Next / Previous search match |
| `⌃⌘S` | Toggle sidebar |
| `⇧⌘]` / `⇧⌘[` | Next / Previous tab |
| `⌃⌘F` | Enter / Exit Full Screen |

---

## Usage Overview

- **Workspaces & Tabs:** Opening a folder creates a project workspace without spawning an untitled draft; reopening an active project focuses its existing window. Selecting a file in the sidebar opens or focuses its tab, retaining editor state, selection, and undo history. Tabs can be moved into separate windows via the **Window** menu.
- **Coflat / Code Switch:** Markdown files (`.md`, `.markdown`) default to **Coflat** mode and remember your preferred mode per file. Switching modes synchronizes unsaved changes and transfers the caret/selection (starting a fresh undo history). Other UTF-8 text files open directly in **Code** mode without loading WebKit.
- **Outline & Navigation:** The sidebar menu button next to the traffic lights offers **Show/Hide Sidebar**, **Files**, **Table of Contents**, and **Open Folder…**. In Coflat mode, both the TOC sidebar and the toolbar section selector list level-one and level-two headings. Explicit jumps (outline, `⌥`-click references, search matches, and external-reload restoration) position the cursor roughly 62.5% down the viewport.
- **Search:** Queries match literal source text. Entering a query replaces the sidebar with a native list of highlighted snippets and 1-based line numbers; `Return`/`⇧Return` navigate matches from the field, arrow keys navigate results, and `Escape` clears search and returns to editing.
- **Local Assets:** Relative images, `.bib`, and `.csl` files resolve inside the active project root (or the file's parent folder for standalone documents). External links open in your default browser. Reopen a document to reload externally modified bibliography or image files.

---

## Architecture & Repository Layout

```text
coflat-app/
├── Sources/
│   ├── Coflat/              # Native macOS AppKit app, WebKit bridge, search, outline, recovery
│   └── DocumentCore/        # Lossless UTF-8/line-ending codec, source search, resource sandboxing
├── web/                     # TypeScript/Vite host bridging @chaoxu/coflat to WKWebView
├── Tests/                   # Swift Testing suites (DocumentCoreTests, CodeEditorTests)
├── Resources/               # Info.plist and bundle metadata
├── scripts/                 # Parallel build, icon generation, license collector, test & benchmark scripts
├── vendor/coflat/           # Self-contained Coflat editor build-input snapshot (+ UPSTREAM.md)
└── Packages/
    ├── CodeEditSourceEditor/ # Vendored & patched native code editor + Pandoc Tree-sitter grammars
    └── CodeEditTextView/     # Vendored & patched Core Text layout engine
```

### Key Design Details

- **Public Editor Boundary:** The frontend resolves `@chaoxu/coflat` strictly to the vendored editor's built public `dist` entrypoints via Vite aliases and TypeScript path mappings, deduplicating runtime peers (`@codemirror/*`, `@citation-js/*`, etc.) in the app bundle.
- **Revisioned Persistence Bridge:** In Coflat mode, the editor CST publishes ordered, revisioned UTF-16 incremental changes to the native persistence mirror (full snapshots are used only for initialization and resynchronization). Saves wait on revision barriers without blocking the main event loop and write immutable snapshots through `NSDocument`'s safe-write path.
- **Recovery & Session Restoration:** Recovery checkpoints are written off the main actor roughly once per second to `~/Library/Application Support/Coflat/Recovery`, protecting untitled drafts and un-autosaved edits. If a WebKit renderer stalls or crashes, a native recovery bar offers **Save Copy…** and **Reload…**. Across normal launches, the app restores open named documents, tabs, windows, empty folder workspaces, caret positions, sidebar state, and expanded directories.
- **Pinned Dependencies:** `bun.lock`, `vendor/coflat/bun.lock`, and `Package.resolved` pin JavaScript and Swift dependencies for reproducible builds. See [`vendor/coflat/UPSTREAM.md`](vendor/coflat/UPSTREAM.md), [`Packages/CodeEditSourceEditor/UPSTREAM.md`](Packages/CodeEditSourceEditor/UPSTREAM.md), and [`Packages/CodeEditTextView/UPSTREAM.md`](Packages/CodeEditTextView/UPSTREAM.md) for upstream revisions and local patches.

---

## Development & Verification

| Command | Description |
| --- | --- |
| `bun run check` | Build vendored editor, run TypeScript typecheck, web unit tests, and Swift Testing suites |
| `bun run build` | Build and ad-hoc sign the release bundle at `build/Coflat.app` |
| `bun run build:editor` | Rebuild only `vendor/coflat/dist` |
| `bun run build:web` | Rebuild editor, typecheck, and bundle WebKit assets to `web-dist/` |
| `bun run test` | Run TypeScript bridge & search unit tests (`bun test web/*.test.ts`) |
| `bun run test:native` | Run native Swift Testing suites (`swift test`) |
| `bun run test:integration` | Build `build/CoflatTests.app` and run end-to-end AppKit + `WKWebView` integration tests |
| `COFLAT_CODE_ONLY=1 bun run test:integration` | Run focused native Code mode & Markdown mode-switching integration tests |
| `python3 scripts/measure-launch.py` | Measure 10 fresh-process launches and memory footprints (requires `build/CoflatTests.app`) |
| `bun run update:coflat` | Refresh the `vendor/coflat/` build-input snapshot from upstream |

- Enable Safari Web Inspector in debug builds by setting `COFLAT_INSPECTOR=1` (disabled by default and excluded from release builds).
- Integration tests run against isolated preferences and recovery storage, writing compositor screenshots and metrics under `build/test-results/`. They require a logged-in macOS graphical session.
- See [PERFORMANCE.md](PERFORMANCE.md) for local launch-time, typing-latency, and memory measurements.
- See [CONTRIBUTING.md](CONTRIBUTING.md) for contribution guidelines and vendored-dependency update instructions.

---

## Boundaries & Limitations

- **Local Distribution:** Builds are ad-hoc signed rather than notarized or Mac App Store sandboxed. Document resource loading is confined to the active file or folder context and does not expose a general filesystem bridge.
- **Editor Scope:** Publication export (PDF/LaTeX/HTML) remains with Pandoc and its Lua filters. No LSP server is configured for Code mode, so IDE diagnostics and semantic completion are not included.
- **Manual QA:** CJK IME composition, VoiceOver accessibility, cross-app clipboard flows, native Save/Cancel sheets, and both system appearances should be manually verified before distribution.

---

## License & Acknowledgments

Released under the [MIT License](LICENSE). Built app bundles include Coflat's MIT license and generated third-party notices for all JavaScript and Swift dependencies.

Built on top of:
- [Coflat](https://github.com/chaoxu/coflat) (`@chaoxu/coflat`) by Chao Xu
- [CodeEditSourceEditor](https://github.com/CodeEditApp/CodeEditSourceEditor) and [CodeEditTextView](https://github.com/CodeEditApp/CodeEditTextView)
- Pandoc Markdown Tree-sitter grammars and queries from [pandocmd-languageserver](https://github.com/sxlxc/pandocmd-languageserver) and [zed-pandoc-markdown](https://github.com/sxlxc/zed-pandoc-markdown)
