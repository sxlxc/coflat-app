#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
if [[ ! -d node_modules ]]; then bun install --frozen-lockfile; fi
# Refresh the sibling's public build; never bundle its private source entrypoints.
(cd ../coflat && if [[ ! -d node_modules ]]; then bun install --frozen-lockfile; fi && bun run build)
bun run typecheck
bun run build:web
swift build --build-system native -c release
APP="$ROOT/build/Coflat.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN_DIR="$(swift build --build-system native -c release --show-bin-path)"
cp "$BIN_DIR/Coflat" "$APP/Contents/MacOS/Coflat"
cp Resources/Info.plist "$APP/Contents/Info.plist"
rm -rf "$APP/Contents/Resources/Web"
cp -R web-dist "$APP/Contents/Resources/Web"
cp ../coflat/LICENSE "$APP/Contents/Resources/Coflat-LICENSE"
swift scripts/icon.swift "$ROOT/.build/Coflat.iconset"
iconutil -c icns "$ROOT/.build/Coflat.iconset" -o "$APP/Contents/Resources/Coflat.icns"
bun scripts/licenses.ts "$APP/Contents/Resources/Third-Party-Notices.txt"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"
du -sh "$APP"
printf 'Built %s\n' "$APP"
