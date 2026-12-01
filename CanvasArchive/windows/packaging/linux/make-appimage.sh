#!/bin/bash
# Wrap the PyInstaller folder build (dist/CanvasArchive/) into one
# double-clickable dist/CanvasArchive-<version>-linux-<arch>.AppImage.
#
#   APPIMAGETOOL=/path/to/appimagetool [APPIMAGE_RUNTIME=/path/to/runtime] packaging/linux/make-appimage.sh 0.2.0
set -euo pipefail
cd "$(dirname "$0")/../.."

VERSION="${1:?usage: make-appimage.sh <version>}"
ARCH="$(uname -m)"
BUILT="dist/CanvasArchive"
[ -x "$BUILT/CanvasArchive" ] || { echo "✗ no build at $BUILT (run packaging/build.py first)"; exit 1; }

APPDIR="build/CanvasArchive.AppDir"
rm -rf "$APPDIR"
mkdir -p "$APPDIR/usr/lib"
cp -R "$BUILT" "$APPDIR/usr/lib/CanvasArchive"
cp build/icons/app.png "$APPDIR/canvasarchive.png"
cat > "$APPDIR/canvasarchive.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=CanvasArchive
Comment=Keep an offline copy of your Canvas courses
Exec=CanvasArchive
Icon=canvasarchive
Categories=Education;
Terminal=false
DESKTOP
cat > "$APPDIR/AppRun" <<'RUN'
#!/bin/sh
exec "$(dirname "$(readlink -f "$0")")/usr/lib/CanvasArchive/CanvasArchive" "$@"
RUN
chmod +x "$APPDIR/AppRun"

OUT="dist/CanvasArchive-$VERSION-linux-$ARCH.AppImage"
# APPIMAGE_RUNTIME: a runtime file fetched beforehand, so appimagetool doesn't
# have to download it itself (that download failed once in CI).
ARCH="$ARCH" "${APPIMAGETOOL:-appimagetool}" ${APPIMAGE_RUNTIME:+--runtime-file "$APPIMAGE_RUNTIME"} "$APPDIR" "$OUT"
ls -l "$OUT"
