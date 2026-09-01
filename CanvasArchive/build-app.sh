#!/bin/bash
# Build a fresh, double-clickable CanvasArchive.app from the current source.
# Run this whenever you want the .app to reflect code changes.
#
#   ./build-app.sh            # release build (default)
#   ./build-app.sh debug      # debug build
#
# Then double-click CanvasArchive.app, or:  open CanvasArchive.app

set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP="CanvasArchive.app"
BIN_NAME="CanvasArchiveApp"

echo "▸ swift build -c $CONFIG"
swift build -c "$CONFIG" --product "$BIN_NAME"

BUILD_DIR=".build/$CONFIG"
BIN="$BUILD_DIR/$BIN_NAME"
RES_BUNDLE="$BUILD_DIR/CanvasArchive_CanvasArchiveCore.bundle"

[ -f "$BIN" ] || { echo "✗ no binary at $BIN"; exit 1; }

echo "▸ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/$BIN_NAME"

# SwiftPM resource bundle must sit next to the executable for Bundle.module.
if [ -d "$RES_BUNDLE" ]; then
  cp -R "$RES_BUNDLE" "$APP/Contents/MacOS/"
else
  echo "  (no resource bundle — KaTeX/viewer assets will be missing; run vendor/fetch-vendor.sh)"
fi

if [ -f "Resources/AppIcon/AppIcon.icns" ]; then
  cp "Resources/AppIcon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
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
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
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
codesign --force --deep --sign - --entitlements "$ENT" "$APP" >/dev/null 2>&1 || \
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
rm -f "$ENT"

# Refresh Finder's cached icon / registration.
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "$APP" >/dev/null 2>&1 || true

echo "✓ $APP  ($CONFIG)  —  double-click it, or:  open $APP"
