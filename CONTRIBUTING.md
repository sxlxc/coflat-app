# Contributing to Coflat for macOS

Thank you for your interest in contributing to Coflat for macOS!

## Prerequisites

- Apple Silicon Mac running **macOS 27.0** or later
- **Swift 6.4** (Apple Command Line Tools or Xcode)
- **Bun 1.4.2+**
- **Node.js 22.12+**

Verify your local toolchain:

```sh
swift --version
xcrun --sdk macosx --show-sdk-version
bun --version
node --version
```

## Development Workflow

1. Fork the repository and create a topic branch from `main`.
2. Install dependencies:
   ```sh
   bun install --frozen-lockfile
   ```
3. Run static checks and unit tests while iterating:
   ```sh
   bun run check
   ```
4. Build the release bundle to verify end-to-end packaging and signing:
   ```sh
   bun run build
   ```
5. Run the GUI integration suite in a logged-in macOS desktop session:
   ```sh
   bun run test:integration
   ```
   For faster iteration on native Code mode and mode switching:
   ```sh
   COFLAT_CODE_ONLY=1 bun run test:integration
   ```

To inspect the embedded `WKWebView` in Safari during debugging, launch a debug build with `COFLAT_INSPECTOR=1`.

## Working with Vendored Dependencies

This repository keeps vendored build inputs in version control so fresh checkouts build offline after dependency installation:

- **`vendor/coflat/`** — Unmodified build-input snapshot of `@chaoxu/coflat`. Make editor and CST changes in the upstream [Coflat repository](https://github.com/chaoxu/coflat), then refresh the snapshot here with:
  ```sh
  bun run update:coflat
  # Or pin a specific revision or ref:
  bun run update:coflat -- <commit-or-ref>
  # Or use a custom fork/mirror:
  COFLAT_UPSTREAM_REPO=https://github.com/<owner>/coflat.git bun run update:coflat
  ```
  Commit the updated snapshot together with `vendor/coflat/UPSTREAM.md`.
- **`Packages/CodeEditSourceEditor/` and `Packages/CodeEditTextView/`** — Vendored Swift packages with documented local patches. Keep [`Packages/CodeEditSourceEditor/UPSTREAM.md`](Packages/CodeEditSourceEditor/UPSTREAM.md) and [`Packages/CodeEditTextView/UPSTREAM.md`](Packages/CodeEditTextView/UPSTREAM.md) accurate whenever updating upstream revisions or local patches.
- **Lockfiles** — Commit updates to `bun.lock`, `vendor/coflat/bun.lock`, or `Package.resolved` (via `swift package resolve`) whenever dependencies intentionally change.

## Pull Request Guidelines

- Keep changes focused and well-tested; add unit tests (`web/*.test.ts`, `Tests/`) or integration coverage (`Sources/Coflat/Integration*.swift`) for behavioral changes.
- Ensure `bun run check`, `bun run build`, and `bun run test:integration` pass before opening a PR.
- For UI or input-handling changes, also manually verify:
  - Chinese/Japanese IME composition
  - VoiceOver navigation
  - Clipboard interactions with other macOS apps
  - Native Save / Cancel sheets
  - Light and Dark system appearances
