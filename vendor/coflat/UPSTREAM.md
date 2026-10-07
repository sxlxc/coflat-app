# Coflat editor build inputs

Repository: `https://github.com/chaoxu/coflat.git`
Revision: `02deaf2b480ff8ff3a429503071ba780a3b3b909`
Requested ref: `02deaf2b480ff8ff3a429503071ba780a3b3b909`

This is an unmodified build-input snapshot exported with Git. Builds do not
require SSH access or a sibling checkout. The upstream lockfile, nested
`vendor/pandocmd-cst` snapshot, and KaTeX patch are included together.
Generated `dist/` and `node_modules/` are excluded from version control.

Only the upstream build script is used here; other package scripts may require
files outside this snapshot. The app consumes the public distribution.

Run `bun run update:coflat` from the app root to fetch the latest upstream
`dev` commit, or `bun run update:coflat -- <commit-or-ref>` to pin a specific
revision. Set `COFLAT_UPSTREAM_REPO` to override the upstream repository URL.
The export paths are maintained in `scripts/update-coflat.sh`.
The updater replaces the snapshot, including removed files, and refuses local
vendor edits unless `--discard-local-changes` is passed before the revision.
Make editor changes upstream, then update this snapshot.

After updating, run `bun run check`, `bun run build`, and
`bun run test:integration`. Review and commit the vendor diff and this file
together in the app repository.
