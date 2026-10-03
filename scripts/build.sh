#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
if [[ ! -d node_modules ]]; then bun install --frozen-lockfile; fi

# Native compilation and icon generation are independent of the web pipeline.
# Drain background work on failures too; never package partial outputs.
trap 'wait' EXIT
# Distributed grammar binaries do not ship their original debug object files.
# A release app needs no dSYM; keep debug builds fully symbolicated.
swift build -c release -debug-info-format none &
native_pid=$!
ICON="$ROOT/.build/Coflat.icns"
(
    if [[ ! -f "$ICON" || scripts/icon.swift -nt "$ICON" ]]; then
        swift scripts/icon.swift "$ROOT/.build/Coflat.iconset"
        iconutil -c icns "$ROOT/.build/Coflat.iconset" -o "$ROOT/.build/Coflat.tmp.icns"
        mv "$ROOT/.build/Coflat.tmp.icns" "$ICON"
    fi
) &
icon_pid=$!

# Refresh the sibling's public build; never bundle its private source entrypoints.
(cd ../coflat && if [[ ! -d node_modules ]]; then bun install --frozen-lockfile; fi && bun run build)
bun run typecheck
bun run build:web
wait "$native_pid"
wait "$icon_pid"
trap - EXIT

APP="$ROOT/build/Coflat.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN_DIR="$(swift build -c release --show-bin-path)"
cp "$BIN_DIR/Coflat" "$APP/Contents/MacOS/Coflat"
# Swift package resources (Tree-sitter highlight queries) travel with the app.
for bundle in "$BIN_DIR"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    destination="$APP/Contents/Resources/$(basename "$bundle")"
    rm -rf "$destination"
    cp -R "$bundle" "$destination"
done
cp Resources/Info.plist "$APP/Contents/Info.plist"
rm -rf "$APP/Contents/Resources/Web"
cp -R web-dist "$APP/Contents/Resources/Web"
cp ../coflat/LICENSE "$APP/Contents/Resources/Coflat-LICENSE"
cp "$ICON" "$APP/Contents/Resources/Coflat.icns"
bun scripts/licenses.ts "$APP/Contents/Resources/Third-Party-Notices.txt"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"
# Replacing files inside an existing bundle does not update its modification date.
# Notify Launch Services so Finder and the Dock notice rebuilt icons and metadata.
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
du -sh "$APP"
printf 'Built %s\n' "$APP"
