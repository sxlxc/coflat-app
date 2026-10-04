#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../vendor/coflat"
# Keep the parser snapshot and KaTeX patch pinned even after dependency updates.
bun install --frozen-lockfile
bun run build
