#!/usr/bin/env bash
# Package SoloCoder.app as the two files `scripts/install.sh` downloads:
#
#   scripts/build_app.sh && scripts/make_release.sh
#
# Uploads nothing; it prints the `gh release create` line that does.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/.build/app/SoloCoder.app"
OUT="$ROOT/.build/release"
ASSET="SoloCoder-macos-arm64.zip"
[[ -d "$APP" ]] || { echo "no bundle at $APP — run scripts/build_app.sh" >&2; exit 1; }

codesign --verify --deep --strict "$APP"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"

rm -rf "$OUT"
mkdir -p "$OUT"
# `ditto`, not `zip`: it keeps the interpreter's symlinks and the signature.
ditto -c -k --norsrc --keepParent "$APP" "$OUT/$ASSET"
(cd "$OUT" && shasum -a 256 "$ASSET" > "$ASSET.sha256")

du -sh "$OUT/$ASSET"
echo "publish with:"
echo "  gh release create v$VERSION $OUT/$ASSET $OUT/$ASSET.sha256 --title \"SoloCoder $VERSION\" --generate-notes"
