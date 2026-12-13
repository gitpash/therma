#!/bin/bash
# Builds release artifacts:
#   - build/Therma.app (+ thermad & install/uninstall scripts in Contents/Resources)
#   - build/Therma-${VERSION}-macos-arm64.zip (and build/Therma.zip)
#   - build/therma-probe-${VERSION}-macos-arm64.tar.gz
#   - build/SHA256SUMS.txt
# No App Sandbox (it blocks AppleSMC), ad-hoc signed.
set -euo pipefail
cd "$(dirname "$0")/.."

RAW_VERSION="${VERSION:-$(git describe --tags --always 2>/dev/null | sed 's/^v//' || echo 0.1.0)}"
if [[ "$RAW_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[0-9A-Za-z.-]+)?$ ]]; then
    VERSION_STR="$RAW_VERSION"
    SHORT_VERSION="${RAW_VERSION%%-*}"
else
    VERSION_STR="${VERSION:-0.1.0}"
    SHORT_VERSION="0.1.0"
fi
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

VERSION_FILE="Sources/ThermaCore/Version.swift"
VERSION_BACKUP="$(mktemp)"
cp "$VERSION_FILE" "$VERSION_BACKUP"
restore_version() {
    cp "$VERSION_BACKUP" "$VERSION_FILE"
    rm -f "$VERSION_BACKUP"
}
trap restore_version EXIT

# Stamp ThermaVersion.current for the duration of the release build (restored on exit).
sed -i '' "s/public static let current = \".*\"/public static let current = \"$VERSION_STR\"/" "$VERSION_FILE"

swift build -c release --product ThermaApp
swift build -c release --product thermad
swift build -c release --product therma-probe
BIN_DIR="$(swift build -c release --show-bin-path)"

APP="build/Therma.app"
APP_ZIP="Therma-${VERSION_STR}-macos-arm64.zip"
PROBE_TAR="therma-probe-${VERSION_STR}-macos-arm64.tar.gz"

rm -rf "$APP" "build/$APP_ZIP" build/Therma.zip "build/$PROBE_TAR" build/SHA256SUMS.txt
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN_DIR/ThermaApp" "$APP/Contents/MacOS/ThermaApp"
cp "$BIN_DIR/thermad" "$APP/Contents/Resources/thermad"
cp scripts/install-helper.sh "$APP/Contents/Resources/install-helper.sh"
cp scripts/uninstall-helper.sh "$APP/Contents/Resources/uninstall-helper.sh"
chmod +x \
    "$APP/Contents/MacOS/ThermaApp" \
    "$APP/Contents/Resources/thermad" \
    "$APP/Contents/Resources/install-helper.sh" \
    "$APP/Contents/Resources/uninstall-helper.sh"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>io.github.gitpash.therma</string>
    <key>CFBundleName</key><string>Therma</string>
    <key>CFBundleDisplayName</key><string>Therma</string>
    <key>CFBundleExecutable</key><string>ThermaApp</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${SHORT_VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Ad-hoc sign, deliberately without entitlements (no App Sandbox: it blocks AppleSMC).
codesign --force -s - "$APP/Contents/Resources/thermad"
codesign --force -s - "$APP"

ditto -c -k --keepParent "$APP" "build/$APP_ZIP"
cp "build/$APP_ZIP" build/Therma.zip

PROBE_STAGE="$(mktemp -d)"
cp "$BIN_DIR/therma-probe" "$PROBE_STAGE/therma-probe"
chmod +x "$PROBE_STAGE/therma-probe"
tar -czf "build/$PROBE_TAR" -C "$PROBE_STAGE" therma-probe
rm -rf "$PROBE_STAGE"

(cd build && shasum -a 256 "$APP_ZIP" "$PROBE_TAR" > SHA256SUMS.txt)

echo "Built version $VERSION_STR:"
echo "  $APP"
echo "  build/$APP_ZIP (+ build/Therma.zip)"
echo "  build/$PROBE_TAR"
echo "  build/SHA256SUMS.txt"
