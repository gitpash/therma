#!/bin/bash
# Installs the Therma root helper (thermad) as a LaunchDaemon. Run with sudo:
#   sudo scripts/install-helper.sh
# Also invoked from inside Therma.app/Contents/Resources/install-helper.sh.
# Idempotent: safe to re-run (replaces binary + plist, cleans up legacy label, reloads daemon).
set -euo pipefail

LABEL="io.github.gitpash.thermad"
LEGACY_LABEL="local.therma.thermad"
DEST_BIN="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
LEGACY_BIN="/Library/PrivilegedHelperTools/$LEGACY_LABEL"
LEGACY_PLIST="/Library/LaunchDaemons/$LEGACY_LABEL.plist"
SOCK="/var/run/therma.sock"
LOG="/var/log/therma-thermad.log"

step() { echo "==> $*"; }

if [[ $EUID -ne 0 ]]; then
    echo "This script must run as root: sudo $0" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC=""
for c in \
    "$SCRIPT_DIR/thermad" \
    "$ROOT/build/Therma.app/Contents/Resources/thermad" \
    "$ROOT/.build/release/thermad"; do
    if [[ -x "$c" ]]; then SRC="$c"; break; fi
done
if [[ -z "$SRC" ]]; then
    echo "thermad binary not found. Run scripts/build-app.sh first (as your normal user)." >&2
    exit 1
fi
step "Using $SRC"

if launchctl print "system/$LEGACY_LABEL" >/dev/null 2>&1 || [[ -e "$LEGACY_PLIST" || -e "$LEGACY_BIN" ]]; then
    step "Cleaning up legacy helper ($LEGACY_LABEL)"
    launchctl bootout "system/$LEGACY_LABEL" 2>/dev/null || true
    rm -f "$LEGACY_PLIST" "$LEGACY_BIN"
fi

step "Stopping any previous daemon (ignore errors if not loaded)"
launchctl bootout "system/$LABEL" 2>/dev/null || true

step "Installing binary to $DEST_BIN"
mkdir -p /Library/PrivilegedHelperTools
install -m 755 -o root -g wheel "$SRC" "$DEST_BIN"

step "Writing $PLIST"
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$DEST_BIN</string>
        <string>--socket</string><string>$SOCK</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$LOG</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLISTEOF
chown root:wheel "$PLIST"
chmod 644 "$PLIST"

step "Loading daemon (launchctl bootstrap system)"
launchctl bootstrap system "$PLIST"

step "Waiting for socket $SOCK"
for _ in $(seq 1 20); do
    [[ -S "$SOCK" ]] && break
    sleep 0.25
done
if [[ -S "$SOCK" ]]; then
    ls -l "$SOCK"
    echo "OK: thermad is running. Log: $LOG"
else
    echo "WARNING: socket did not appear. Check $LOG" >&2
    exit 1
fi
