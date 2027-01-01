#!/bin/bash
set -e

INSTALL_DIR="$HOME/.config/edid-override"
EDID_DIR="$INSTALL_DIR/edids"
OLD_EDID="$INSTALL_DIR/edid.bin"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/com.edid-override.plist"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "=== mac-edid-override installer ==="
echo ""

# Check for Xcode Command Line Tools
if ! xcode-select -p &>/dev/null; then
    echo "ERROR: Xcode Command Line Tools required."
    echo "Install with: xcode-select --install"
    exit 1
fi

# Compile
echo "Compiling..."
clang -fmodules -framework Foundation -framework CoreGraphics -framework IOKit -framework AppKit \
    -o "$SCRIPT_DIR/edid_override" "$SCRIPT_DIR/edid_override.m"
clang -fmodules -framework Foundation -framework CoreGraphics -framework IOKit \
    -o "$SCRIPT_DIR/edid_check" "$SCRIPT_DIR/edid_check.m"
echo "  OK"

fail() {
    echo "ERROR: $1"
    echo ""
    echo "Usage: ./install.sh MONITOR_ID EDID_FILE [MONITOR_ID EDID_FILE ...]"
    echo "Example: ./install.sh 10AC0843 edids/dell-u4025qw.bin"
    echo "With no arguments, reinstalls and keeps the EDIDs already installed."
    echo ""
    echo "Connected monitors:"
    "$SCRIPT_DIR/edid_override" --status || true
    exit 1
}

# Check every MONITOR_ID EDID_FILE pair before installing anything
if [ $(($# % 2)) -ne 0 ]; then
    fail "Each EDID file needs a monitor ID."
fi
if [ $# -eq 0 ] && [ ! -f "$OLD_EDID" ] && ! ls "$EDID_DIR"/*.bin &>/dev/null; then
    fail "No EDID installed yet. Pass a monitor ID and an EDID file."
fi

MONITOR_IDS=()
EDID_FILES=()
while [ $# -gt 0 ]; do
    MONITOR_ID="$(echo "$1" | tr 'a-f' 'A-F')"
    EDID_FILE="$2"
    shift 2

    if [[ ! "$MONITOR_ID" =~ ^[0-9A-F]{8}$ ]]; then
        fail "Invalid monitor ID: $MONITOR_ID (expected 8 hex digits, like 10AC0843)"
    fi
    if [ ! -f "$EDID_FILE" ]; then
        fail "EDID file not found: $EDID_FILE"
    fi
    FILE_ID="$("$SCRIPT_DIR/edid_override" --id "$EDID_FILE" 2>/dev/null)" || fail "Not a valid EDID file: $EDID_FILE"
    if [ "$FILE_ID" != "$MONITOR_ID" ]; then
        fail "$EDID_FILE is for monitor $FILE_ID, not $MONITOR_ID"
    fi

    MONITOR_IDS+=("$MONITOR_ID")
    EDID_FILES+=("$EDID_FILE")
done

echo "Install dir: $INSTALL_DIR"
echo ""

# Install files
echo "Installing..."
mkdir -p "$EDID_DIR"
# Stop the daemon and delete the old binaries: macOS kills a signed binary that was overwritten in place.
# Confirm it really stopped, or the old daemon could reapply the old EDID during the migration below
if [ -f "$LAUNCH_AGENT" ]; then
    launchctl unload "$LAUNCH_AGENT" 2>/dev/null || true
fi
daemon_running() {
    launchctl list com.edid-override >/dev/null 2>&1 || pgrep -f "$INSTALL_DIR/edid_override --daemon" >/dev/null
}
for _ in 1 2 3 4 5 6 7 8 9 10; do
    daemon_running || break
    sleep 0.5
done
if daemon_running; then
    echo "ERROR: the EDID override daemon is still running, so nothing was installed."
    echo "Stop it with: launchctl unload \"$LAUNCH_AGENT\"   (or: pkill -f \"$INSTALL_DIR/edid_override --daemon\")"
    echo "Then run ./install.sh again."
    exit 1
fi
# Older versions applied a single edid.bin to the first external display, whatever its model.
# Clear that override first, so the display is matched by its own ID and not by the old EDID's
if [ -f "$OLD_EDID" ]; then
    echo "  Migrating $OLD_EDID"
    if ! "$SCRIPT_DIR/edid_override" --clear "$OLD_EDID"; then
        echo "ERROR: could not clear the old EDID override, so nothing was installed."
        echo "The old file is kept at $OLD_EDID. Replug the monitor, then run ./install.sh again."
        echo "The daemon stays stopped until then."
        exit 1
    fi
    OLD_ID="$("$SCRIPT_DIR/edid_override" --id "$OLD_EDID" 2>/dev/null)" || OLD_ID=""
    if [ -n "$OLD_ID" ] && [ ! -f "$EDID_DIR/$OLD_ID.bin" ]; then
        mv "$OLD_EDID" "$EDID_DIR/$OLD_ID.bin"
    else
        echo "  WARNING: not a valid EDID, or one is already installed for that monitor. Kept as $OLD_EDID.old"
        mv "$OLD_EDID" "$OLD_EDID.old"
    fi
fi
rm -f "$INSTALL_DIR/edid_override" "$INSTALL_DIR/edid_check"
cp "$SCRIPT_DIR/edid_override" "$INSTALL_DIR/edid_override"
cp "$SCRIPT_DIR/edid_check" "$INSTALL_DIR/edid_check"
for i in "${!MONITOR_IDS[@]}"; do
    cp "${EDID_FILES[$i]}" "$EDID_DIR/${MONITOR_IDS[$i]}.bin"
done
chmod +x "$INSTALL_DIR/edid_override" "$INSTALL_DIR/edid_check"
echo "  Binaries installed to $INSTALL_DIR"
echo "  Installed EDIDs:"
ls -1 "$EDID_DIR"

# Enable daemon and inject EDID
echo "Enabling EDID override..."
"$INSTALL_DIR/edid_override" --enable

echo ""
echo "Checking display status..."
"$INSTALL_DIR/edid_check"

echo ""
echo "=== Installation complete ==="
echo ""
echo "Installed EDIDs are applied to matching monitors now, on login and on reconnect."
echo "You should see high refresh rate options in System Settings > Displays."
echo ""
echo "Useful commands:"
echo "  $INSTALL_DIR/edid_check              # Check current status"
echo "  $INSTALL_DIR/edid_override --reset   # Stop daemon and remove override"
echo "  $INSTALL_DIR/edid_override           # Re-enable daemon and inject"
echo "  $INSTALL_DIR/edid_override --enable  # Explicit alias for the same action"
echo "  ./uninstall.sh                       # Full uninstall"
