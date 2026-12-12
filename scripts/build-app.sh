#!/bin/bash
# Builds release and assembles build/Therma.app (+ thermad inside Resources) and build/Therma.zip.
# No App Sandbox (it blocks AppleSMC), ad-hoc signed.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product ThermaApp
swift build -c release --product thermad
BIN_DIR="$(swift build -c release --show-bin-path)"

APP="build/Therma.app"
rm -rf "$APP" build/Therma.zip
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/ThermaApp" "$APP/Contents/MacOS/ThermaApp"
cp "$BIN_DIR/thermad" "$APP/Contents/Resources/thermad"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.therma.app</string>
    <key>CFBundleName</key><string>Therma</string>
    <key>CFBundleDisplayName</key><string>Therma</string>
    <key>CFBundleExecutable</key><string>ThermaApp</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Ad-hoc sign, deliberately without entitlements (no App Sandbox: it blocks AppleSMC).
codesign --force -s - "$APP/Contents/Resources/thermad"
codesign --force -s - "$APP"

ditto -c -k --keepParent "$APP" build/Therma.zip
echo "Built $APP and build/Therma.zip"
