#!/usr/bin/env bash
# Safely tear down local SSH tunnel, clean session credentials/state, AND stop the billable Colab session.
# Usage:
#   ./stop.sh [SESSION] [LOCAL_PORT=18100]
#   ./stop.sh [--session NAME] [--port 18100]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

SESSION="llm"
LOCAL_PORT="18100"
POS_IDX=0

while [ $# -gt 0 ]; do
  case "$1" in
    --session|-s)
      [ $# -ge 2 ] || { echo "Missing value for $1" >&2; exit 1; }
      SESSION="$2"; shift 2
      ;;
    --port|-p)
      [ $# -ge 2 ] || { echo "Missing value for $1" >&2; exit 1; }
      LOCAL_PORT="$2"; shift 2
      ;;
    -h|--help)
      sed -n '2,5p' "$0"
      exit 0
      ;;
    *)
      if [ "$POS_IDX" -eq 0 ]; then
        SESSION="$1"
      elif [ "$POS_IDX" -eq 1 ]; then
        LOCAL_PORT="$1"
      else
        echo "Unknown arg: $1" >&2; exit 1
      fi
      POS_IDX=$((POS_IDX + 1))
      shift
      ;;
  esac
done

validate_session_and_port "$SESSION" "$LOCAL_PORT"

PIDFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.pid"
SSH_PIDFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.ssh.pid"
METAFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.env"
TOKEN_FILE="${STATE_DIR}/session-${SESSION}.token"
KNOWN_HOSTS_FILE="${STATE_DIR}/known_hosts.${SESSION}"
ENDPOINT_FILE="${STATE_DIR}/session-${SESSION}.endpoint"

kill_verified_pidfile() {
  local pf="$1" expected_substr="$2" label="$3"
  [ -f "$pf" ] && [ ! -L "$pf" ] && [ -O "$pf" ] || { rm -f "$pf" 2>/dev/null || true; return 0; }
  local pid cmdline
  pid="$(tr -d '\r\n' < "$pf" 2>/dev/null || true)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -ne "$$" ] && kill -0 "$pid" 2>/dev/null; then
    cmdline="$(ps -p "$pid" -o args= 2>/dev/null || true)"
    if [[ "$cmdline" == *"$expected_substr"* ]]; then
      echo "[stop] Stopping ${label} PID ${pid}..."
      kill "$pid" 2>/dev/null || true
    fi
  fi
  rm -f "$pf"
}

kill_verified_pidfile "$PIDFILE" "tunnel.sh" "tunnel supervisor"
kill_verified_pidfile "$SSH_PIDFILE" "127.0.0.1:${LOCAL_PORT}:127.0.0.1:" "SSH forward"

escaped_session="$(printf '%s' "$SESSION" | sed -E 's/[][(){}.^$+*?|\\]/\\&/g')"
pkill -u "$(id -u)" -f "127\\.0\\.0\\.1:${LOCAL_PORT}:127\\.0\\.0\\.1:.*-s[[:space:]]+'?${escaped_session}'?([[:space:]]|$)" 2>/dev/null || true

rm -f "$METAFILE" "$TOKEN_FILE" "$KNOWN_HOSTS_FILE" "$ENDPOINT_FILE"

resolve_colab_bin
echo "[stop] Stopping Colab session '${SESSION}' (from ${SCRIPT_DIR})..."
"$COLAB_BIN_RESOLVED" stop -s "$SESSION" || true

echo ""
echo "=== Active sessions ==="
"$COLAB_BIN_RESOLVED" sessions || true
echo "=== Compute unit usage ==="
"$COLAB_BIN_RESOLVED" usage || true
