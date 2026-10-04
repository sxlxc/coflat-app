#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bun run build:web
swift build --force-resolved-versions
APP="$PWD/build/CoflatTests.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN_DIR="$(swift build --show-bin-path)"
cp "$BIN_DIR/Coflat" "$APP/Contents/MacOS/Coflat"
# Swift package resources (Tree-sitter highlight queries) travel with the app.
for bundle in "$BIN_DIR"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    destination="$APP/Contents/Resources/$(basename "$bundle")"
    rm -rf "$destination"
    cp -R "$bundle" "$destination"
done
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier prof.chaoxu.coflat.tests' "$APP/Contents/Info.plist"
rm -rf "$APP/Contents/Resources/Web"
cp -R web-dist "$APP/Contents/Resources/Web"
codesign --force --sign - --timestamp=none "$APP"
RECOVERY_DIR="$(mktemp -d /private/tmp/coflat-test-recovery.XXXXXX)"
trap 'rm -rf "$RECOVERY_DIR"' EXIT
COFLAT_TEST_RECOVERY_DIR="$RECOVERY_DIR" COFLAT_TEST_OUTPUT="$PWD/build/test-results" "$APP/Contents/MacOS/Coflat" --integration-test
