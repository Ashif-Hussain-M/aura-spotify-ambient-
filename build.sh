#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="Aura"
BUNDLE_ID="com.aura.nowplaying"
BUILD_DIR="$ROOT_DIR/build"
STAGING_APP="$BUILD_DIR/${APP_NAME}.app"
INSTALL_APP="/Applications/${APP_NAME}.app"

cd "$ROOT_DIR"

echo "==> Building ${APP_NAME} (release)..."
if swift build -c release --arch arm64 --arch x86_64 2>/dev/null; then
    BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/${APP_NAME}"
    echo "    Built universal binary (arm64 + x86_64)"
else
    swift build -c release --arch x86_64
    BIN_PATH="$(swift build -c release --arch x86_64 --show-bin-path)/${APP_NAME}"
    echo "    Built x86_64 binary"
fi

if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: Binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Generating app icon..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
ICNS_PATH="$BUILD_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR" "$ICNS_PATH"
mkdir -p "$BUILD_DIR"
swift "$ROOT_DIR/scripts/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"

echo "==> Assembling ${APP_NAME}.app bundle..."
rm -rf "$STAGING_APP"
mkdir -p "$STAGING_APP/Contents/MacOS" "$STAGING_APP/Contents/Resources"

cp "$BIN_PATH" "$STAGING_APP/Contents/MacOS/${APP_NAME}"
chmod +x "$STAGING_APP/Contents/MacOS/${APP_NAME}"
cp "$ICNS_PATH" "$STAGING_APP/Contents/Resources/AppIcon.icns"

cat > "$STAGING_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Aura reads the current Spotify track to match visuals to your music.</string>
</dict>
</plist>
EOF

echo "==> Installing to ${INSTALL_APP}..."
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    pkill -x "$APP_NAME" || true
    sleep 0.4
fi

rm -rf "$INSTALL_APP"
ditto "$STAGING_APP" "$INSTALL_APP"

echo "==> Code signing (ad-hoc)..."
codesign --force --deep -s - "$INSTALL_APP"
codesign --verify --verbose=2 "$INSTALL_APP"

echo "==> Launching ${APP_NAME}..."
open "$INSTALL_APP"

echo "Done! Aura is now running in your menu bar."
