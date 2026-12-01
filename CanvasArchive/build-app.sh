#!/bin/bash
# Build a fresh, double-clickable CanvasArchive.app from the current source.
# Run this whenever you want the .app to reflect code changes.
#
#   ./build-app.sh            # release build for this Mac (default)
#   ./build-app.sh debug      # debug build
#   UNIVERSAL=1 ./build-app.sh   # one app for Intel and Apple Silicon Macs
#   APP_VERSION=0.2.0 ./build-app.sh   # version shown in Finder / About
#
# Then double-click CanvasArchive.app, or:  open CanvasArchive.app

set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP="CanvasArchive.app"
BIN_NAME="CanvasArchiveApp"
APP_VERSION="${APP_VERSION:-0.1.0}"
ARCH_FLAGS=()
[ "${UNIVERSAL:-0}" = 1 ] && ARCH_FLAGS=(--arch arm64 --arch x86_64)

echo "▸ swift build -c $CONFIG ${ARCH_FLAGS[*]:-}"
swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product "$BIN_NAME"

BUILD_DIR="$(swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"
BIN="$BUILD_DIR/$BIN_NAME"
RES_BUNDLE="$BUILD_DIR/CanvasArchive_CanvasArchiveCore.bundle"

[ -f "$BIN" ] || { echo "✗ no binary at $BIN"; exit 1; }

echo "▸ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/$BIN_NAME"

# The resource bundle goes in Contents/Resources, where
# CanvasArchiveCoreResources looks first. Without it the app has no offline
# maths/viewer files, so refuse to build a broken app.
[ -d "$RES_BUNDLE" ] || { echo "✗ no resource bundle at $RES_BUNDLE (run Resources/vendor/fetch-vendor.sh)"; exit 1; }
cp -R "$RES_BUNDLE" "$APP/Contents/Resources/"

if [ -f "Resources/AppIcon/AppIcon.icns" ]; then
  cp "Resources/AppIcon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>CanvasArchiveApp</string>
    <key>CFBundleIdentifier</key><string>app.canvasarchive.mac</string>
    <key>CFBundleName</key><string>CanvasArchive</string>
    <key>CFBundleDisplayName</key><string>CanvasArchive</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>LSApplicationCategoryType</key><string>public.app-category.education</string>
</dict>
</plist>
PLIST

echo "PkgInfo" > /dev/null; printf 'APPL????' > "$APP/Contents/PkgInfo"

# Ad-hoc sign so Gatekeeper lets it run locally, and entitlements apply.
ENT="$(mktemp -t canvasarchive-ent).plist"
cat > "$ENT" <<'ENTP'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key><false/>
    <key>com.apple.security.network.client</key><true/>
    <key>com.apple.security.files.user-selected.read-write</key><true/>
    <key>com.apple.security.files.downloads.read-write</key><true/>
</dict>
</plist>
ENTP
# An unsigned Apple Silicon binary won't start at all, so a signing failure stops the build.
codesign --force --deep --sign - --entitlements "$ENT" "$APP"
rm -f "$ENT"
codesign --verify --deep --strict "$APP"
"$APP/Contents/MacOS/$BIN_NAME" --self-check

# Refresh Finder's cached icon / registration.
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "$APP" >/dev/null 2>&1 || true

echo "✓ $APP  ($CONFIG, $(lipo -archs "$APP/Contents/MacOS/$BIN_NAME"), version $APP_VERSION)  —  double-click it, or:  open $APP"
