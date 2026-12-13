#!/bin/bash
# Removes the Therma root helper. Run with sudo:  sudo scripts/uninstall-helper.sh
# Also invoked from inside Therma.app/Contents/Resources/uninstall-helper.sh.
# Idempotent. thermad restores fans to automatic on SIGTERM (sent by bootout).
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

step "Stopping daemon (fans return to automatic on shutdown)"
launchctl bootout "system/$LABEL" 2>/dev/null || echo "    (not loaded)"

if launchctl print "system/$LEGACY_LABEL" >/dev/null 2>&1 || [[ -e "$LEGACY_PLIST" || -e "$LEGACY_BIN" ]]; then
    step "Stopping and removing legacy helper ($LEGACY_LABEL)"
    launchctl bootout "system/$LEGACY_LABEL" 2>/dev/null || true
    rm -f "$LEGACY_PLIST" "$LEGACY_BIN"
fi

step "Removing $PLIST"
rm -f "$PLIST"
step "Removing $DEST_BIN"
rm -f "$DEST_BIN"
step "Removing $SOCK"
rm -f "$SOCK"
step "Removing $LOG"
rm -f "$LOG"

echo "Done. Therma helper is uninstalled."
