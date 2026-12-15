#!/usr/bin/env bash
# ==============================================================================
# [macOS / MacBook - Experimental / 未在 macOS 实机验证]
# Installs or uninstalls the macOS LaunchAgent for dualnet-autotun-macos.sh
# ==============================================================================

set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: install-macos-autotun.sh is for macOS (Darwin) only." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$HOME/.local/share/dualnet-kit"
AGENT_DIR="$HOME/Library/LaunchAgents"
PLIST_NAME="com.dualnet.autotun.plist"
PLIST_DEST="$AGENT_DIR/$PLIST_NAME"
GUI_DOMAIN="gui/$(id -u)"

if [[ "${1:-}" == "--uninstall" ]]; then
  launchctl bootout "$GUI_DOMAIN/com.dualnet.autotun" 2>/dev/null || launchctl bootout "$GUI_DOMAIN" "$PLIST_DEST" 2>/dev/null || launchctl unload -w "$PLIST_DEST" 2>/dev/null || true
  rm -f "$PLIST_DEST" "$INSTALL_DIR/dualnet-autotun-macos.sh"
  echo "Uninstalled $PLIST_DEST and removed $INSTALL_DIR/dualnet-autotun-macos.sh"
  exit 0
fi

mkdir -p "$INSTALL_DIR" "$AGENT_DIR" "$HOME/Library/Logs"
cp "$SCRIPT_DIR/dualnet-autotun-macos.sh" "$INSTALL_DIR/dualnet-autotun-macos.sh"
chmod 755 "$INSTALL_DIR/dualnet-autotun-macos.sh"

sed -e "s|__INSTALL_DIR__|$INSTALL_DIR|g" -e "s|__HOME__|$HOME|g" \
  "$SCRIPT_DIR/$PLIST_NAME" > "$PLIST_DEST"

launchctl bootout "$GUI_DOMAIN" "$PLIST_DEST" 2>/dev/null || launchctl unload "$PLIST_DEST" 2>/dev/null || true
if launchctl bootstrap "$GUI_DOMAIN" "$PLIST_DEST" 2>/dev/null; then
  :
else
  launchctl load -w "$PLIST_DEST"
fi

echo "Installed LaunchAgent: $PLIST_DEST"
echo "Current macOS network service order (ensure Wi-Fi ranks ABOVE iPhone USB):"
networksetup -listnetworkserviceorder || true
echo ""
echo "Dry-run check:"
"$INSTALL_DIR/dualnet-autotun-macos.sh" --dry-run || true
