#!/usr/bin/env bash
# Hardened SSH local port-forward from 127.0.0.1:<LOCAL_PORT> -> Colab server (:8090)
# Usage:
#   ./tunnel.sh [SESSION] [LOCAL_PORT=18100] [--bg] [--no-auth]
#   ./tunnel.sh [--session NAME] [--port 18100] [--bg] [--no-auth]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
init_colors

SESSION="llm"
LOCAL_PORT="18100"
MODE="fg"
AUTH_OVERRIDE=""
POS_IDX=0

while [ $# -gt 0 ]; do
  case "$1" in
    --bg) MODE="--bg"; shift ;;
    fg) MODE="fg"; shift ;;
    --no-auth) AUTH_OVERRIDE="none"; shift ;;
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

REMOTE_PORT="${REMOTE_PORT:-8090}"
validate_session_and_port "$SESSION" "$LOCAL_PORT"
if [[ ! "$REMOTE_PORT" =~ ^[0-9]+$ ]] || [ "$REMOTE_PORT" -lt 1 ] || [ "$REMOTE_PORT" -gt 65535 ]; then
  echo "[tunnel] Error: invalid REMOTE_PORT '$REMOTE_PORT'." >&2
  exit 1
fi

ensure_state_dir
resolve_colab_bin
ensure_ssh_key

PIDFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.pid"
SSH_PIDFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.ssh.pid"
LOGFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.log"
METAFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.env"
TOKEN_FILE="${STATE_DIR}/session-${SESSION}.token"
KNOWN_HOSTS_FILE="${STATE_DIR}/known_hosts.${SESSION}"
ENDPOINT_FILE="${STATE_DIR}/session-${SESSION}.endpoint"

_PROFILE_OVERRIDE="${PROFILE_NAME:-}"
_GPU_OVERRIDE="${GPU_TYPE:-}"
_ENGINE_OVERRIDE="${ENGINE_TYPE:-}"
_MODEL_OVERRIDE="${MODEL_ID:-}"
_CTX_OVERRIDE="${MODEL_CTX:-}"
_PI_API_OVERRIDE="${PI_API:-}"
_AUTH_OVERRIDE="${AUTH_OVERRIDE:-${COLAB_AUTH_MODE:-}}"
AUTH_MODE="${_AUTH_OVERRIDE:-token}"
load_metafile "$METAFILE"

read_api_key() {
  API_KEY=""
  [ "$AUTH_MODE" = "none" ] && return 0
  if [ -n "${LLM_API_KEY:-}" ] && [[ "$LLM_API_KEY" =~ ^[a-zA-Z0-9._-]{16,256}$ ]]; then
    API_KEY="$LLM_API_KEY"
    return 0
  fi
  if [ -s "$TOKEN_FILE" ]; then
    assert_safe_file "$TOKEN_FILE"
    local tok
    tok="$(tr -d '\r\n' < "$TOKEN_FILE" 2>/dev/null || true)"
    [[ "$tok" =~ ^[a-zA-Z0-9._-]{16,256}$ ]] && API_KEY="$tok"
  fi
}

API_KEY=""
read_api_key
MODELS_JSON=""

probe_models() {
  local resp http_code
  read_api_key
  if [ -n "$API_KEY" ]; then
    resp="$(curl -sS -m 2 --config - -w $'\n%{http_code}' "http://127.0.0.1:${LOCAL_PORT}/v1/models" 2>/dev/null <<EOF || true
header = "Authorization: Bearer ${API_KEY}"
EOF
)"
  else
    resp="$(curl -sS -m 2 -w $'\n%{http_code}' "http://127.0.0.1:${LOCAL_PORT}/v1/models" 2>/dev/null || true)"
  fi
  http_code="${resp##*$'\n'}"
  if [ "$http_code" = "200" ]; then
    MODELS_JSON="${resp%$'\n'*}"
    return 0
  fi
  return 1
}

clear_line() { [ "$LOCAL_IS_TTY" -eq 1 ] && printf '\r\033[K' || true; }
fmt_duration() { printf '%02d:%02d' $(($1 / 60)) $(($1 % 60)); }

wait_for_tunnel() {
  local pid="$1" max_wait="$2" label="$3"
  local t0=$SECONDS last_probe=-1 frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') idx=0
  [ "$LOCAL_IS_TTY" -eq 0 ] && [ -n "$label" ] && printf '%s\n' "$label"

  while true; do
    local elapsed=$((SECONDS - t0))
    if ! kill -0 "$pid" 2>/dev/null; then
      clear_line; return 2
    fi
    [ "$elapsed" -ge "$max_wait" ] && break
    if [ "$last_probe" -lt 0 ] || [ $((elapsed - last_probe)) -ge 1 ]; then
      last_probe=$elapsed
      if probe_models; then
        clear_line; return 0
      fi
    fi
    if [ "$LOCAL_IS_TTY" -eq 1 ] && [ -n "$label" ]; then
      printf '\r\033[K  %s%s%s %s %s%s%s' \
        "$C_CYAN" "${frames[$idx]}" "$C_RESET" "$label" "$C_DIM" "$(fmt_duration "$elapsed")" "$C_RESET"
      idx=$(( (idx + 1) % ${#frames[@]} )); sleep 0.2
    else
      sleep 1
    fi
  done
  clear_line
  return 1
}

detect_model_id() {
  if [ -n "${MODEL_ID:-}" ]; then
    printf '%s' "$MODEL_ID"; return 0
  fi
  if [ -n "$MODELS_JSON" ]; then
    local parsed
    parsed="$(python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
    items = d.get("data") or []
    if items and isinstance(items[0], dict) and items[0].get("id"):
        print(items[0]["id"])
except Exception:
    pass
' <<<"$MODELS_JSON" 2>/dev/null || true)"
    [ -n "$parsed" ] && { printf '%s' "$parsed"; return 0; }
  fi
  printf '%s' "${PROFILE_NAME:-$SESSION}"
}

print_ready_summary() {
  local tunnel_mode_desc="$1" model_id stop_cmd auth_desc key_expr curl_auth pi_provider
  read_api_key
  model_id="$(detect_model_id)"
  pi_provider="colab-${PROFILE_NAME:-$SESSION}"

  if [ "$PWD" = "$SCRIPT_DIR" ]; then
    stop_cmd="./stop.sh ${SESSION} ${LOCAL_PORT}"
  else
    stop_cmd="${SCRIPT_DIR}/stop.sh ${SESSION} ${LOCAL_PORT}"
  fi

  if [ -n "$API_KEY" ] && [ -f "$TOKEN_FILE" ]; then
    auth_desc="Bearer token in ${TOKEN_FILE} (0600)"
    key_expr="\$(cat \"${TOKEN_FILE}\")"
    curl_auth="-H \"Authorization: Bearer \$(cat \"${TOKEN_FILE}\")\" "
  elif [ -n "$API_KEY" ]; then
    auth_desc="Bearer token via \$LLM_API_KEY"
    key_expr="\${LLM_API_KEY}"
    curl_auth="-H \"Authorization: Bearer \${LLM_API_KEY}\" "
  else
    auth_desc="disabled (--no-auth)"
    key_expr="sk-local"
    curl_auth=""
  fi

  printf '\n'
  printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_GREEN" "$C_RESET"
  printf '%s│%s  %s● %s — READY (200 OK)%s\n' "$C_GREEN" "$C_RESET" "$C_GREEN$C_BOLD" "$model_id" "$C_RESET"
  printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_GREEN" "$C_RESET"
  printf '  %s%-19s%s %sONLINE%s %s(Colab %s, session: %s)%s\n' \
    "$C_DIM" "Status" "$C_RESET" "$C_GREEN$C_BOLD" "$C_RESET" "$C_DIM" "${GPU_TYPE:-GPU}" "$SESSION" "$C_RESET"
  printf '  %s%-19s%s %s / ctx %s\n' "$C_DIM" "Engine / Context" "$C_RESET" "${ENGINE_TYPE:-auto}" "${MODEL_CTX:-auto}"
  printf '  %s%-19s%s %s\n' "$C_DIM" "Tunnel Mode" "$C_RESET" "$tunnel_mode_desc"
  printf '  %s%-19s%s 127.0.0.1:%s (GatewayPorts=no)\n' "$C_DIM" "Local Bind" "$C_RESET" "$LOCAL_PORT"
  printf '  %s%-19s%s %shttp://127.0.0.1:%s/v1%s\n' "$C_DIM" "OpenAI Base URL" "$C_RESET" "$C_CYAN" "$LOCAL_PORT" "$C_RESET"
  if [ "${PI_API:-openai-completions}" = "anthropic-messages" ]; then
    printf '  %s%-19s%s %shttp://127.0.0.1:%s%s\n' "$C_DIM" "Anthropic Base URL" "$C_RESET" "$C_CYAN" "$LOCAL_PORT" "$C_RESET"
  fi
  printf '  %s%-19s%s %s\n' "$C_DIM" "API Auth" "$C_RESET" "$auth_desc"
  printf '\n'
  printf '  %spi coding agent%s\n' "$C_BOLD" "$C_RESET"
  printf '    %spi --provider %s --model %s%s\n' "$C_CYAN" "$pi_provider" "$model_id" "$C_RESET"
  printf '\n'
  printf '  %sOpenAI env%s\n' "$C_BOLD" "$C_RESET"
  printf '    %sexport OPENAI_BASE_URL="http://127.0.0.1:%s/v1"%s\n' "$C_CYAN" "$LOCAL_PORT" "$C_RESET"
  printf '    %sexport OPENAI_API_KEY="%s"%s\n' "$C_CYAN" "$key_expr" "$C_RESET"
  printf '    %sexport OPENAI_MODEL="%s"%s\n' "$C_CYAN" "$model_id" "$C_RESET"
  printf '\n'
  printf '  %sQuick curl check%s\n' "$C_BOLD" "$C_RESET"
  printf '    %scurl -s %shttp://127.0.0.1:%s/v1/models | head -c 200; echo%s\n' "$C_DIM" "$curl_auth" "$LOCAL_PORT" "$C_RESET"
  printf '\n'
  printf '  %sStop & end Colab billing when done%s\n' "$C_BOLD" "$C_RESET"
  printf '    %s%s%s\n' "$C_YELLOW$C_BOLD" "$stop_cmd" "$C_RESET"
  printf '%s────────────────────────────────────────────────────────────────────────%s\n\n' "$C_DIM" "$C_RESET"
}

SSH_PID=""
CLEANED_UP=0
cleanup() {
  [ "$CLEANED_UP" -eq 1 ] && return 0
  CLEANED_UP=1
  clear_line
  printf '\n%s[tunnel]%s Stopped.\n' "$C_YELLOW" "$C_RESET"
  if [ -n "$SSH_PID" ] && kill -0 "$SSH_PID" 2>/dev/null; then
    kill "$SSH_PID" 2>/dev/null || true
    wait "$SSH_PID" 2>/dev/null || true
  fi
  rm -f "$SSH_PIDFILE"
  if [ -f "$PIDFILE" ] && [ "$(cat "$PIDFILE" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$PIDFILE"
  fi
}

run_loop() {
  local printed_summary=0 wait_label rc proxy_cmd
  proxy_cmd="$(ssh_proxy_quote "$COLAB_BIN_RESOLVED") ssh --proxy-mode -s $(ssh_proxy_quote "$SESSION") -i $(ssh_proxy_quote "$KEY")"

  assert_safe_file "$PIDFILE"
  printf '%s\n' "$$" > "$PIDFILE"
  chmod 600 "$PIDFILE"

  trap 'cleanup; exit 0' INT TERM
  trap cleanup EXIT

  while true; do
    if ! check_active_session_and_sync_hostkey "$SESSION" "$KNOWN_HOSTS_FILE" "$ENDPOINT_FILE"; then
      clear_line
      printf '%s[tunnel]%s Colab session %s%s%s is not active; exiting without re-creating VM.\n' \
        "$C_YELLOW" "$C_RESET" "$C_BOLD" "$SESSION" "$C_RESET" >&2
      return 1
    fi

    if [ "$printed_summary" -eq 0 ] && [ "${TUNNEL_QUIET_SUMMARY:-0}" != "1" ]; then
      wait_label="Opening SSH tunnel to 127.0.0.1:${LOCAL_PORT}..."
    else
      wait_label=""
      printf '%s[tunnel]%s Connecting 127.0.0.1:%s -> Colab(%s):%s ...\n' \
        "$C_CYAN" "$C_RESET" "$LOCAL_PORT" "$SESSION" "$REMOTE_PORT"
    fi

    assert_safe_file "$KNOWN_HOSTS_FILE"
    assert_safe_file "$SSH_PIDFILE"
    ssh -N \
      -F /dev/null \
      -L "127.0.0.1:${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT}" \
      -i "$KEY" \
      -o IdentitiesOnly=yes \
      -o ForwardAgent=no \
      -o ForwardX11=no \
      -o PermitLocalCommand=no \
      -o GatewayPorts=no \
      -o "ProxyCommand=${proxy_cmd}" \
      -o StrictHostKeyChecking=accept-new \
      -o "UserKnownHostsFile=${KNOWN_HOSTS_FILE}" \
      -o ExitOnForwardFailure=yes \
      -o ServerAliveInterval=20 \
      -o ServerAliveCountMax=3 \
      -o ConnectTimeout=20 \
      root@colab < /dev/null &
    SSH_PID=$!
    printf '%s\n' "$SSH_PID" > "$SSH_PIDFILE"
    chmod 600 "$SSH_PIDFILE"

    rc=0
    wait_for_tunnel "$SSH_PID" 60 "$wait_label" || rc=$?
    if [ "$rc" -eq 0 ]; then
      if [ "$printed_summary" -eq 0 ] && [ "${TUNNEL_QUIET_SUMMARY:-0}" != "1" ]; then
        print_ready_summary "foreground (Ctrl+C to close tunnel; Colab VM stays running)"
        printed_summary=1
      elif [ "$printed_summary" -eq 1 ]; then
        printf '%s[tunnel]%s Reconnected at %s: http://127.0.0.1:%s/v1 %s(200 OK)%s\n' \
          "$C_GREEN" "$C_RESET" "$(date '+%H:%M:%S')" "$LOCAL_PORT" "$C_GREEN" "$C_RESET"
      fi
    fi

    wait "$SSH_PID" || true
    SSH_PID=""
    rm -f "$SSH_PIDFILE"
    printf '%s[tunnel]%s Disconnected at %s. Checking session & reconnecting in 3s...\n' \
      "$C_YELLOW" "$C_RESET" "$(date '+%H:%M:%S')"
    sleep 3
  done
}

is_our_tunnel_pid() {
  local pid="$1" cmdline=""
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  cmdline="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ "$cmdline" == *"tunnel.sh"* && "$cmdline" == *"$SESSION"* ]]
}

if [ "$MODE" = "--bg" ]; then
  assert_safe_file "$PIDFILE"
  assert_safe_file "$LOGFILE"
  if [ -f "$PIDFILE" ]; then
    existing_pid="$(tr -d '\r\n' < "$PIDFILE" 2>/dev/null || true)"
    if is_our_tunnel_pid "$existing_pid"; then
      if probe_models; then
        print_ready_summary "background (already running, PID ${existing_pid}, log: ${LOGFILE})"
      else
        printf '%s[tunnel]%s Already running (PID %s) on 127.0.0.1:%s, waiting for 200 OK (log: %s)\n' \
          "$C_CYAN" "$C_RESET" "$existing_pid" "$LOCAL_PORT" "$LOGFILE"
      fi
      exit 0
    fi
    rm -f "$PIDFILE"
  fi

  if ! check_active_session_and_sync_hostkey "$SESSION" "$KNOWN_HOSTS_FILE" "$ENDPOINT_FILE"; then
    printf '[tunnel] Error: Colab session '\''%s'\'' is not active. Run ./start.sh first.\n' "$SESSION" >&2
    exit 1
  fi

  : > "$LOGFILE"
  chmod 600 "$LOGFILE"
  bg_args=("$SESSION" "$LOCAL_PORT" fg)
  [ "$AUTH_MODE" = "none" ] && bg_args+=(--no-auth)
  TUNNEL_QUIET_SUMMARY=1 nohup "${SCRIPT_DIR}/tunnel.sh" "${bg_args[@]}" > "$LOGFILE" 2>&1 < /dev/null &
  bg_pid=$!
  printf '%s\n' "$bg_pid" > "$PIDFILE"
  chmod 600 "$PIDFILE"

  rc=0
  wait_for_tunnel "$bg_pid" 30 "Opening SSH tunnel to 127.0.0.1:${LOCAL_PORT}..." || rc=$?
  if [ "$rc" -eq 0 ]; then
    print_ready_summary "background (PID ${bg_pid}, log: ${LOGFILE})"
    exit 0
  elif [ "$rc" -eq 2 ]; then
    printf '[tunnel] Background tunnel exited unexpectedly. Log (%s):\n' "$LOGFILE" >&2
    cat "$LOGFILE" >&2 || true
    rm -f "$PIDFILE"
    exit 1
  fi

  printf '%s[tunnel]%s Started in background (PID %s), still waiting for /v1/models 200 OK.\n' \
    "$C_YELLOW" "$C_RESET" "$bg_pid"
  printf '  Check log: %s\n' "$LOGFILE"
else
  run_loop
fi
