#!/bin/bash
# Build CanvasArchive for Macs and make one disk image per kind of Mac:
#   dist/CanvasArchive-<version>-mac-apple-silicon.dmg
#   dist/CanvasArchive-<version>-mac-intel.dmg
# Each app is checked to start (the Intel one through Rosetta on an Apple
# Silicon Mac) before it is packed.
#
#   ./make-dmg.sh 0.2.0
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:?usage: make-dmg.sh <version>}"
BIN="Contents/MacOS/CanvasArchiveApp"
UNIVERSAL=1 APP_VERSION="$VERSION" ./build-app.sh

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p dist

make_dmg() {   # <arch> <file label>
  local arch="$1" label="$2"
  local stage="$WORK/$label"
  mkdir -p "$stage"
  cp -R CanvasArchive.app "$stage/"
  lipo "$stage/CanvasArchive.app/$BIN" -thin "$arch" -output "$WORK/bin-$arch"
  mv "$WORK/bin-$arch" "$stage/CanvasArchive.app/$BIN"
  codesign --force --deep --sign - --preserve-metadata=entitlements "$stage/CanvasArchive.app"
  codesign --verify --deep --strict "$stage/CanvasArchive.app"
  [ "$(lipo -archs "$stage/CanvasArchive.app/$BIN")" = "$arch" ] || { echo "✗ $label is not $arch"; exit 1; }

  if [ "$arch" = "$(uname -m)" ]; then
    "$stage/CanvasArchive.app/$BIN" --self-check
  elif [ "$arch" = x86_64 ] && arch -x86_64 /usr/bin/true 2>/dev/null; then
    arch -x86_64 "$stage/CanvasArchive.app/$BIN" --self-check
  else
    echo "note: $label was not started here (this Mac can't run $arch); CI starts it on an Intel Mac"
  fi

  ln -s /Applications "$stage/Applications"
  local dmg="dist/CanvasArchive-$VERSION-$label.dmg"
  rm -f "$dmg"
  hdiutil create -quiet -volname "CanvasArchive" -srcfolder "$stage" -format UDZO "$dmg"
  echo "✓ $dmg ($(du -h "$dmg" | cut -f1))"
}

make_dmg arm64 mac-apple-silicon
make_dmg x86_64 mac-intel
