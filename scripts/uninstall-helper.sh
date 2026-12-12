#!/bin/bash
# Removes the Therma root helper. Run with sudo:  sudo scripts/uninstall-helper.sh
# Idempotent. thermad restores fans to automatic on SIGTERM (sent by bootout).
set -euo pipefail

LABEL="local.therma.thermad"
DEST_BIN="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
SOCK="/var/run/therma.sock"
LOG="/var/log/therma-thermad.log"

step() { echo "==> $*"; }

if [[ $EUID -ne 0 ]]; then
    echo "This script must run as root: sudo $0" >&2
    exit 1
fi

step "Stopping daemon (fans return to automatic on shutdown)"
launchctl bootout "system/$LABEL" 2>/dev/null || echo "    (not loaded)"

step "Removing $PLIST"
rm -f "$PLIST"
step "Removing $DEST_BIN"
rm -f "$DEST_BIN"
step "Removing $SOCK"
rm -f "$SOCK"
step "Removing $LOG"
rm -f "$LOG"

echo "Done. Therma helper is uninstalled."
