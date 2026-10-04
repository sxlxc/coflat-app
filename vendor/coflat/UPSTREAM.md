# Coflat editor build inputs

Vendored from `chaoxu/coflat` at revision
`cc5e2faa052d4d13f0514be23f6414c29e8f6de4` (package version `2.1.1`).
This snapshot was exported from the local Coflat Git repository at that commit;
building this app does not require access to that repository or any sibling checkout.

The copied files are unmodified upstream build inputs: `src/`, `vendor/`,
`patches/`, `editor.ts`, `numeric.ts`, `latex.ts`, `tsconfig.json`,
`tsconfig.editor.json`, `vite.editor.config.ts`,
`scripts/editor-package-manifest.mjs`, `package.json`, `bun.lock`, and `LICENSE`.
The nested `vendor/pandocmd-cst` snapshot and KaTeX patch are required inputs.
Generated `dist/` and `node_modules/` are deliberately excluded.

This is a build-input snapshot, not the full upstream development checkout.
Only the upstream `build` script is used here; other upstream package scripts
may refer to tooling or fixtures that are not included. The app consumes the
generated public distribution, not private editor sources.

To update, export the same paths from a tested upstream commit, replacing this
snapshot (including removed files), then record the new revision above. Keep the
upstream lockfile, parser snapshot, and patches together. If the build starts
using additional files, include those too. Run `bun run check`, `bun run build`,
and `bun run test:integration` from the app root after updating.
