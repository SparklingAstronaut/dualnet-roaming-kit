#!/usr/bin/env bash
# ==============================================================================
# [macOS / MacBook - Experimental / 未在 macOS 实机验证]
# Automatically enables/disables Mihomo TUN based on whether "iPhone USB"
# tethering has an active IPv4 address and default router on macOS.
#
# Environment overrides:
#   DUALNET_USB_PORT_NAME="iPhone USB"
#   DUALNET_MIHOMO_API="http://127.0.0.1:9097"
#   DUALNET_MIHOMO_SECRET=""
#   DUALNET_LOG_FILE="$HOME/Library/Logs/dualnet-autotun.log"
# ==============================================================================

set -euo pipefail

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=true
fi

USB_PORT_NAME="${DUALNET_USB_PORT_NAME:-iPhone USB}"
MIHOMO_API="${DUALNET_MIHOMO_API:-http://127.0.0.1:9097}"
MIHOMO_SECRET="${DUALNET_MIHOMO_SECRET:-}"
LOG_FILE="${DUALNET_LOG_FILE:-$HOME/Library/Logs/dualnet-autotun.log}"
STATE_DIR="${DUALNET_STATE_DIR:-$HOME/.local/share/dualnet-kit}"
STATE_FILE="$STATE_DIR/autotun-macos.state"

mkdir -p "$(dirname "$LOG_FILE")" "$STATE_DIR"

log() {
  local msg
  msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  printf '%s\n' "$msg" >> "$LOG_FILE"
  if [[ "$DRY_RUN" == true ]]; then
    printf '%s\n' "$msg"
  fi
}

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: dualnet-autotun-macos.sh is for macOS (Darwin) only." >&2
  exit 1
fi

find_iphone_usb_bsd_dev() {
  networksetup -listallhardwareports 2>/dev/null | awk -v port="$USB_PORT_NAME" '
    $0 == "Hardware Port: " port { found=1; next }
    found && $1 == "Device:" { print $2; exit }
    /^Hardware Port:/ { found=0 }
  '
}

is_iphone_usb_ready() {
  local dev="$1"
  local ipv4 router status
  if [[ -z "$dev" ]]; then
    return 1
  fi
  status="$(ifconfig "$dev" 2>/dev/null | awk '/status:/{print $2; exit}' || true)"
  if [[ -n "$status" && "$status" != "active" ]]; then
    return 1
  fi
  ipv4="$(ipconfig getifaddr "$dev" 2>/dev/null || true)"
  if [[ -z "$ipv4" || "$ipv4" == 169.254.* ]]; then
    return 1
  fi
  router="$(ipconfig getoption "$dev" router 2>/dev/null || true)"
  if [[ -z "$router" ]]; then
    router="$(route -n get -ifscope "$dev" default 2>/dev/null | awk '/gateway:/{print $2; exit}' || true)"
  fi
  [[ -n "$router" ]]
}

curl_mihomo() {
  local method="$1"
  local path="$2"
  local body="${3:-}"
  local -a args
  args=(-fsS --max-time 3 -X "$method" "${MIHOMO_API%/}${path}")
  if [[ -n "$MIHOMO_SECRET" ]]; then
    args+=(-H "Authorization: Bearer $MIHOMO_SECRET")
  fi
  if [[ -n "$body" ]]; then
    args+=(-H "Content-Type: application/json" -d "$body")
  fi
  curl "${args[@]}"
}

get_current_tun_state() {
  local cfg_json
  cfg_json="$(curl_mihomo GET "/configs" 2>/dev/null || true)"
  if [[ -z "$cfg_json" ]]; then
    echo "unreachable"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$cfg_json" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    print("true" if bool(data.get("tun", {}).get("enable", False)) else "false")
except Exception:
    print("unknown")
'
  else
    if printf '%s' "$cfg_json" | grep -Eq '"tun":\{[^}]*"enable":[[:space:]]*true'; then
      echo "true"
    elif printf '%s' "$cfg_json" | grep -Eq '"tun":\{[^}]*"enable":[[:space:]]*false'; then
      echo "false"
    else
      echo "unknown"
    fi
  fi
}

main() {
  local usb_dev desired current prev_state
  usb_dev="$(find_iphone_usb_bsd_dev || true)"

  if is_iphone_usb_ready "$usb_dev"; then
    desired="true"
  else
    desired="false"
  fi

  current="$(get_current_tun_state)"
  prev_state=""
  if [[ -f "$STATE_FILE" ]]; then
    prev_state="$(cat "$STATE_FILE" 2>/dev/null || true)"
  fi

  if [[ "$DRY_RUN" == true ]]; then
    log "DRY_RUN usb_port='$USB_PORT_NAME' bsd_dev='${usb_dev:-none}' desired_tun=$desired current_tun=$current"
    exit 0
  fi

  if [[ "$current" == "unreachable" ]]; then
    log "WARN Mihomo API unreachable at $MIHOMO_API (desired_tun=$desired, usb_dev=${usb_dev:-none})"
    exit 0
  fi

  if [[ "$current" == "$desired" && "$prev_state" == "$desired" ]]; then
    exit 0
  fi

  if [[ "$current" != "$desired" ]]; then
    if curl_mihomo PATCH "/configs" "{\"tun\":{\"enable\":${desired}}}" >/dev/null; then
      log "Applied tun.enable=$desired via $MIHOMO_API (usb_dev=${usb_dev:-none}, was=$current)"
      if [[ "$desired" == "false" ]]; then
        dscacheutil -flushcache 2>/dev/null || true
        log "Flushed macOS directory service DNS cache after disconnect"
      fi
    else
      log "ERROR Failed patching tun.enable=$desired via $MIHOMO_API"
      exit 1
    fi
  fi

  printf '%s\n' "$desired" > "$STATE_FILE"
}

main "$@"
