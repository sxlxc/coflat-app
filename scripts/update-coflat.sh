#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

repository="${COFLAT_UPSTREAM_REPO:-https://github.com/chaoxu/coflat.git}"
discard=false
if [[ "${1:-}" == '--discard-local-changes' ]]; then
    discard=true
    shift
fi
if [[ $# -gt 1 || "${1:-}" == -* ]]; then
    echo 'Usage: bun run update:coflat [--discard-local-changes] [commit-or-ref]' >&2
    exit 1
fi
# Upstream develops on dev; main is not the default branch.
ref="${1:-refs/heads/dev}"
if [[ "$discard" == false && -n "$(git status --porcelain --untracked-files=all -- vendor/coflat)" ]]; then
    echo 'vendor/coflat has local changes. Commit them or pass --discard-local-changes to replace them.' >&2
    exit 1
fi

temporary="$(mktemp -d "${TMPDIR:-/tmp}/coflat-update.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
git init --quiet "$temporary/repo"
git -C "$temporary/repo" fetch --quiet --depth=1 "$repository" "$ref"
revision="$(git -C "$temporary/repo" rev-parse 'FETCH_HEAD^{commit}')"
paths=(src vendor patches editor.ts numeric.ts latex.ts tsconfig.json
    tsconfig.editor.json vite.editor.config.ts scripts/editor-package-manifest.mjs
    package.json bun.lock LICENSE)
mkdir "$temporary/snapshot"
git -C "$temporary/repo" archive "$revision" -- "${paths[@]}" | tar -x -C "$temporary/snapshot"
for path in "${paths[@]}"; do
    [[ -e "$temporary/snapshot/$path" ]] || { echo "Missing upstream build input: $path" >&2; exit 1; }
done
cat > "$temporary/snapshot/UPSTREAM.md" <<EOF
# Coflat editor build inputs

Repository: \`$repository\`
Revision: \`$revision\`
Requested ref: \`$ref\`

This is an unmodified build-input snapshot exported with Git. Builds do not
require SSH access or a sibling checkout. The upstream lockfile, nested
\`vendor/pandocmd-cst\` snapshot, and KaTeX patch are included together.
Generated \`dist/\` and \`node_modules/\` are excluded from version control.

Only the upstream build script is used here; other package scripts may require
files outside this snapshot. The app consumes the public distribution.

Run \`bun run update:coflat\` from the app root to fetch the latest upstream
\`dev\` commit, or \`bun run update:coflat -- <commit-or-ref>\` to pin a specific
revision. Set \`COFLAT_UPSTREAM_REPO\` to override the upstream repository URL.
The export paths are maintained in \`scripts/update-coflat.sh\`.
The updater replaces the snapshot, including removed files, and refuses local
vendor edits unless \`--discard-local-changes\` is passed before the revision.
Make editor changes upstream, then update this snapshot.

After updating, run \`bun run check\`, \`bun run build\`, and
\`bun run test:integration\`. Review and commit the vendor diff and this file
together in the app repository.
EOF
# Preserve installed dependencies for incremental builds, but remove stale
# sources and generated distribution files. All fetching/exporting finished
# successfully before changing the current snapshot.
rsync -a --delete --exclude='/node_modules/' "$temporary/snapshot/" vendor/coflat/
echo "Updated Coflat to $revision"
