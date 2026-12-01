#!/bin/bash
# Build CanvasArchive for every Mac (Intel and Apple Silicon in one app), check
# it starts on both, and wrap it in dist/CanvasArchive-<version>-mac.dmg.
#
#   ./make-dmg.sh 0.2.0
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:?usage: make-dmg.sh <version>}"
UNIVERSAL=1 APP_VERSION="$VERSION" ./build-app.sh

ARCHS="$(lipo -archs CanvasArchive.app/Contents/MacOS/CanvasArchiveApp)"
[ "$ARCHS" = "x86_64 arm64" ] || { echo "✗ expected an Intel + Apple Silicon app, got: $ARCHS"; exit 1; }
# The Intel half, run through Rosetta where this Mac has it (Apple Silicon).
if [ "$(uname -m)" = arm64 ] && arch -x86_64 /usr/bin/true 2>/dev/null; then
  arch -x86_64 CanvasArchive.app/Contents/MacOS/CanvasArchiveApp --self-check
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R CanvasArchive.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
mkdir -p dist
DMG="dist/CanvasArchive-$VERSION-mac.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "CanvasArchive" -srcfolder "$STAGE" -format UDZO "$DMG"
echo "✓ $DMG ($(du -h "$DMG" | cut -f1))"
