#!/usr/bin/env bash
# Shared security, validation, state-directory, SSH, and token helpers for colab-llm.
# Sourced by start.sh, tunnel.sh, and stop.sh.

umask 077

COLAB_BIN="${COLAB_BIN:-$HOME/.local/bin/colab}"
KEY="${COLAB_SSH_KEY:-$HOME/.ssh/id_ed25519_colab}"
STATE_DIR="${COLAB_STATE_DIR:-$HOME/.local/state/colab-llm}"

init_colors() {
  LOCAL_IS_TTY=0
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    LOCAL_IS_TTY=1
  fi
  if [ "$LOCAL_IS_TTY" -eq 1 ]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_CYAN=$'\033[36m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_RED=$'\033[31m'
  else
    C_RESET="" C_BOLD="" C_DIM="" C_CYAN="" C_GREEN="" C_YELLOW="" C_RED=""
  fi
}

validate_session_and_port() {
  local sess="$1" port="$2"
  if [[ ! "$sess" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]; then
    echo "[colab-llm] Error: invalid session name '$sess' (alphanumeric, '.', '_', '-', max 64 chars)." >&2
    exit 1
  fi
  if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then
    echo "[colab-llm] Error: invalid local port '$port' (expected integer 1024..65535)." >&2
    exit 1
  fi
  if [[ "$KEY" == *$'\n'* ]] || [[ "$COLAB_BIN" == *$'\n'* ]] || [[ "$STATE_DIR" == *$'\n'* ]]; then
    echo "[colab-llm] Error: newline characters are not permitted in paths." >&2
    exit 1
  fi
}

ensure_state_dir() {
  mkdir -p "$(dirname "$STATE_DIR")"
  if [ -L "$STATE_DIR" ]; then
    echo "[colab-llm] Security error: STATE_DIR '$STATE_DIR' must not be a symlink." >&2
    exit 1
  fi
  mkdir -p -m 700 "$STATE_DIR"
  if [ ! -d "$STATE_DIR" ] || [ ! -O "$STATE_DIR" ]; then
    echo "[colab-llm] Security error: STATE_DIR '$STATE_DIR' is not owned by the current user." >&2
    exit 1
  fi
  chmod 700 "$STATE_DIR"
}

assert_safe_file() {
  local f="$1"
  if [ -L "$f" ]; then
    echo "[colab-llm] Security error: refusing to use symlink '$f'." >&2
    exit 1
  fi
  if [ -e "$f" ] && [ ! -O "$f" ]; then
    echo "[colab-llm] Security error: '$f' is not owned by the current user." >&2
    exit 1
  fi
}

resolve_colab_bin() {
  if command -v "$COLAB_BIN" >/dev/null 2>&1; then
    COLAB_BIN_RESOLVED="$(command -v "$COLAB_BIN")"
  elif [ -x "$COLAB_BIN" ]; then
    COLAB_BIN_RESOLVED="$COLAB_BIN"
  else
    echo "[colab-llm] Error: colab CLI not found at '$COLAB_BIN'." >&2
    echo "[colab-llm] Install google-colab-cli or set COLAB_BIN=/path/to/colab." >&2
    exit 1
  fi
}

ssh_proxy_quote() {
  local s="$1"
  s="${s//%/%%}"
  s="${s//\'/\'\\\'\'}"
  printf "'%s'" "$s"
}

ensure_ssh_key() {
  local key_dir
  key_dir="$(dirname "$KEY")"
  if [ -L "$key_dir" ] || [ -L "$KEY" ] || [ -L "${KEY}.pub" ]; then
    echo "[colab-llm] Security error: SSH key path '$KEY' (or its parent) must not be a symlink." >&2
    exit 1
  fi
  if [ ! -d "$key_dir" ]; then
    mkdir -p -m 700 "$key_dir"
  elif [ -O "$key_dir" ] && [ "$(basename "$key_dir")" = ".ssh" ]; then
    chmod 700 "$key_dir" 2>/dev/null || true
  fi
  if [ ! -f "$KEY" ]; then
    printf '%s[colab-llm]%s Generating dedicated ed25519 SSH key for Colab at %s ...\n' "$C_CYAN" "$C_RESET" "$KEY"
    ssh-keygen -t ed25519 -N "" -C "colab-cli" -f "$KEY"
  fi
  assert_safe_file "$KEY"
  chmod 600 "$KEY"
  if [ -f "${KEY}.pub" ]; then
    assert_safe_file "${KEY}.pub"
    chmod 644 "${KEY}.pub"
  fi
}

sync_known_hosts_for_endpoint() {
  local status_text="$1" known_hosts_file="$2" endpoint_file="$3"
  local current_ep="" prev_ep=""
  if [[ "$status_text" =~ ^\[[^]]+\][[:space:]]+([^[:space:]|]+) ]]; then
    current_ep="${BASH_REMATCH[1]}"
  fi
  assert_safe_file "$known_hosts_file"
  assert_safe_file "$endpoint_file"
  if [ -f "$endpoint_file" ]; then
    prev_ep="$(tr -d '\r\n' < "$endpoint_file" 2>/dev/null || true)"
  fi
  if [ -n "$current_ep" ] && [ "$current_ep" != "$prev_ep" ]; then
    rm -f "$known_hosts_file"
    printf '%s\n' "$current_ep" > "$endpoint_file"
    chmod 600 "$endpoint_file"
  fi
}

check_active_session_and_sync_hostkey() {
  local sess="$1" known_hosts_file="$2" endpoint_file="$3"
  local st_rc=0 st_out
  st_out="$("$COLAB_BIN_RESOLVED" status -s "$sess" 2>&1)" || st_rc=$?
  if [ "$st_rc" -ne 0 ] || grep -qiE "not found|no active sessions|does not exist" <<<"$st_out"; then
    return 1
  fi
  sync_known_hosts_for_endpoint "$st_out" "$known_hosts_file" "$endpoint_file"
  return 0
}

# Strict key=value parser without `source` or `eval`
load_metafile() {
  local f="$1" line k v
  [ -f "$f" ] || return 0
  assert_safe_file "$f"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      ""|\#*) continue ;;
    esac
    [[ "$line" == *=* ]] || continue
    k="${line%%=*}"
    v="${line#*=}"
    if [[ "$v" =~ ^\"(.*)\"$ ]]; then
      v="${BASH_REMATCH[1]}"
    elif [[ "$v" =~ ^\'(.*)\'$ ]]; then
      v="${BASH_REMATCH[1]}"
    fi
    if [[ ! "$v" =~ ^[a-zA-Z0-9._:/-]+$ ]]; then
      continue
    fi
    case "$k" in
      PROFILE_NAME) [ -z "${_PROFILE_OVERRIDE:-}" ] && PROFILE_NAME="$v" ;;
      GPU_TYPE)     [ -z "${_GPU_OVERRIDE:-}" ]     && GPU_TYPE="$v" ;;
      ENGINE_TYPE)  [ -z "${_ENGINE_OVERRIDE:-}" ]  && ENGINE_TYPE="$v" ;;
      MODEL_ID)     [ -z "${_MODEL_OVERRIDE:-}" ]   && MODEL_ID="$v" ;;
      MODEL_CTX)    [ -z "${_CTX_OVERRIDE:-}" ]     && MODEL_CTX="$v" ;;
      PI_API)       [ -z "${_PI_API_OVERRIDE:-}" ]  && PI_API="$v" ;;
      AUTH_MODE)    [ -z "${_AUTH_OVERRIDE:-}" ]    && AUTH_MODE="$v" ;;
    esac
  done < "$f"
}
