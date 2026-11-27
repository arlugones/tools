#!/usr/bin/env bash
# Hardened multi-model Colab launcher for LLMs/VLMs that exceed local 8 GB VRAM.
# Supports llama.cpp (GGUF + OpenAI/Anthropic APIs), vLLM (FP8/BF16/tool-calling),
# and Project Maya (giant MoEs on G4), tunneled securely to 127.0.0.1:<PORT>.
#
# Usage:
#   ./start.sh --list
#   ./start.sh <profile> [--port 18100] [--session llm] [--ctx N] [--gpu T4|L4|A100|G4|H100]
#              [--register-pi] [--no-auth] [--bg] [--no-wait]
#
# Examples:
#   ./start.sh gemma4-31b-l4 --bg --register-pi
#   ./start.sh qwen3.8-27b-l4 --port 18101 --session qwen --bg
#   ./start.sh hy4-flash-g4 --bg
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
init_colors

PROFILE_ARG=""
LOCAL_PORT="18100"
SESSION=""
CTX_OVERRIDE=""
GPU_OVERRIDE=""
TUNNEL_MODE="fg"
WAIT_FOR_GPU="1"
AUTH_MODE="${COLAB_AUTH_MODE:-token}"
REGISTER_PI=0
LIST_ONLY=0
LLAMACPP_REF="${LLAMACPP_REF:-master}"
MAYA_REF_OVERRIDE=""
ALLOW_NO_HF_TOKEN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --list|-l)      LIST_ONLY=1; shift ;;
    --profile)
      [ $# -ge 2 ] || { echo "Missing value for --profile" >&2; exit 1; }
      PROFILE_ARG="$2"; shift 2
      ;;
    --port|-p)
      [ $# -ge 2 ] || { echo "Missing value for $1" >&2; exit 1; }
      LOCAL_PORT="$2"; shift 2
      ;;
    --session|-s)
      [ $# -ge 2 ] || { echo "Missing value for $1" >&2; exit 1; }
      SESSION="$2"; shift 2
      ;;
    --ctx)
      [ $# -ge 2 ] || { echo "Missing value for --ctx" >&2; exit 1; }
      CTX_OVERRIDE="$2"; shift 2
      ;;
    --gpu)
      [ $# -ge 2 ] || { echo "Missing value for --gpu" >&2; exit 1; }
      GPU_OVERRIDE="$2"; shift 2
      ;;
    --maya-ref)
      [ $# -ge 2 ] || { echo "Missing value for --maya-ref" >&2; exit 1; }
      MAYA_REF_OVERRIDE="$2"; shift 2
      ;;
    --llamacpp-ref)
      [ $# -ge 2 ] || { echo "Missing value for --llamacpp-ref" >&2; exit 1; }
      LLAMACPP_REF="$2"; shift 2
      ;;
    --register-pi)  REGISTER_PI=1; shift ;;
    --allow-no-hf-token) ALLOW_NO_HF_TOKEN=1; shift ;;
    --no-auth)      AUTH_MODE="none"; shift ;;
    --bg)           TUNNEL_MODE="--bg"; shift ;;
    --no-wait)      WAIT_FOR_GPU="0"; shift ;;
    -h|--help)
      sed -n '2,16p' "$0"
      exit 0
      ;;
    -*)
      echo "Unknown arg: $1" >&2; exit 1
      ;;
    *)
      if [ -z "$PROFILE_ARG" ]; then
        PROFILE_ARG="$1"; shift
      else
        echo "Unexpected extra positional arg: $1" >&2; exit 1
      fi
      ;;
  esac
done

if [ "$LIST_ONLY" -eq 1 ]; then
  python3 - "${SCRIPT_DIR}/profiles" <<'PY'
import json, sys
from pathlib import Path

pdir = Path(sys.argv[1])
print(f"{'PROFILE':<24} {'GPU':<5} {'ENGINE':<9} {'CTX':>7}  {'MODEL / DESCRIPTION'}")
print("-" * 92)
for f in sorted(pdir.glob("*.json")):
    d = json.loads(f.read_text())
    print(f"{d['name']:<24} {d['gpu']:<5} {d['engine']:<9} {d['context']:>7}  {d.get('description', d.get('served_model_name', ''))}")
PY
  exit 0
fi

[ -n "$PROFILE_ARG" ] || {
  echo "Usage: ./start.sh <profile> [options]  (run ./start.sh --list to see profiles)" >&2
  exit 1
}

if [ -f "$PROFILE_ARG" ]; then
  PROFILE_FILE="$PROFILE_ARG"
elif [ -f "${SCRIPT_DIR}/profiles/${PROFILE_ARG}.json" ]; then
  PROFILE_FILE="${SCRIPT_DIR}/profiles/${PROFILE_ARG}.json"
elif [ -f "${SCRIPT_DIR}/profiles/${PROFILE_ARG}" ]; then
  PROFILE_FILE="${SCRIPT_DIR}/profiles/${PROFILE_ARG}"
else
  echo "[start] Error: profile '$PROFILE_ARG' not found. Run ./start.sh --list." >&2
  exit 1
fi

eval "$(python3 - "$PROFILE_FILE" "$GPU_OVERRIDE" "$CTX_OVERRIDE" "$MAYA_REF_OVERRIDE" <<'PY'
import json, re, shlex, sys

pfile, gpu_ov, ctx_ov, maya_ov = sys.argv[1:]
d = json.load(open(pfile, encoding="utf-8"))

name = d["name"]
gpu = (gpu_ov or d["gpu"]).upper()
if gpu not in {"T4", "L4", "A100", "G4", "H100"}:
    raise SystemExit(f"Unsupported GPU in profile: {gpu}")

engine = d["engine"]
if engine not in {"llamacpp", "vllm", "maya"}:
    raise SystemExit(f"Unsupported engine in profile: {engine}")

ctx = int(ctx_ov) if ctx_ov else int(d["context"])
if not (2048 <= ctx <= 1048576):
    raise SystemExit(f"Invalid context length: {ctx}")

high_mem = bool(d.get("high_mem", False)) and gpu in {"T4", "A100"}
repo = d.get("repo", "")
quant = d.get("quant", "")
served = d.get("served_model_name", name)
maya_model = d.get("maya_model", "")
maya_ref = maya_ov or d.get("maya_ref", "v1.1.74")
pi_api = d.get("pi_api", "openai-completions")
min_disk_gb = int(d.get("min_disk_gb", 40))
requires_hf = bool(d.get("requires_hf_token", False))
trust_remote = bool(d.get("trust_remote_code", False))
extra_args = [str(x) for x in d.get("extra_args", [])]

for val in [name, repo, quant, served, maya_model, maya_ref, pi_api] + extra_args:
    if "\n" in val or "\r" in val or "\x00" in val:
        raise SystemExit(f"Control characters not permitted in profile field: {val!r}")

if not re.match(r"^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$", name):
    raise SystemExit(f"Invalid profile name: {name}")

print(f"PROFILE_NAME={shlex.quote(name)}")
print(f"GPU_TYPE={shlex.quote(gpu)}")
print(f"HIGH_MEM={1 if high_mem else 0}")
print(f"ENGINE_TYPE={shlex.quote(engine)}")
print(f"HF_REPO={shlex.quote(repo)}")
print(f"GGUF_QUANT={shlex.quote(quant)}")
print(f"SERVED_MODEL={shlex.quote(served)}")
print(f"MODEL_CTX={shlex.quote(str(ctx))}")
print(f"MAYA_MODEL={shlex.quote(maya_model)}")
print(f"MAYA_REF={shlex.quote(maya_ref)}")
print(f"PI_API={shlex.quote(pi_api)}")
print(f"MIN_DISK_GB={shlex.quote(str(min_disk_gb))}")
print(f"REQUIRES_HF_TOKEN={1 if requires_hf else 0}")
print(f"TRUST_REMOTE_CODE={1 if trust_remote else 0}")
print("EXTRA_ARGS_JSON=" + shlex.quote(json.dumps(extra_args)))
PY
)"

SESSION="${SESSION:-$PROFILE_NAME}"
validate_session_and_port "$SESSION" "$LOCAL_PORT"

if [[ ! "$LLAMACPP_REF" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,127}$ ]] || [[ "$LLAMACPP_REF" == *..* ]]; then
  echo "[start] Error: unsafe LLAMACPP_REF '$LLAMACPP_REF'." >&2
  exit 1
fi
if [[ ! "$MAYA_REF" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,127}$ ]] || [[ "$MAYA_REF" == *..* ]]; then
  echo "[start] Error: unsafe MAYA_REF '$MAYA_REF'." >&2
  exit 1
fi
if [[ "$AUTH_MODE" != "token" && "$AUTH_MODE" != "none" ]]; then
  echo "[start] Error: invalid COLAB_AUTH_MODE '$AUTH_MODE' (expected 'token' or 'none')." >&2
  exit 1
fi

HF_LOCAL_TOKEN="${HF_TOKEN:-}"
if [[ "$HF_LOCAL_TOKEN" == *$'\n'* ]] || [[ "$HF_LOCAL_TOKEN" == *$'\r'* ]]; then
  echo "[start] Error: HF_TOKEN must not contain newline characters." >&2
  exit 1
fi
if [ "$REQUIRES_HF_TOKEN" -eq 1 ] && [ -z "$HF_LOCAL_TOKEN" ] && [ "$ALLOW_NO_HF_TOKEN" -eq 0 ]; then
  echo "[start] Error: profile '$PROFILE_NAME' ($HF_REPO) usually requires a gated Hugging Face token." >&2
  echo "[start] Export HF_TOKEN=hf_... first, or pass --allow-no-hf-token to continue anyway." >&2
  exit 1
fi

ensure_state_dir
resolve_colab_bin

for req_bin in ssh ssh-keygen curl python3; do
  if ! command -v "$req_bin" >/dev/null 2>&1; then
    echo "[start] Error: required command '$req_bin' not found in PATH." >&2
    exit 1
  fi
done

TOKEN_FILE="${STATE_DIR}/session-${SESSION}.token"
KNOWN_HOSTS_FILE="${STATE_DIR}/known_hosts.${SESSION}"
ENDPOINT_FILE="${STATE_DIR}/session-${SESSION}.endpoint"
METAFILE="${STATE_DIR}/tunnel-${SESSION}-${LOCAL_PORT}.env"

ensure_ssh_key

ensure_api_token() {
  local force_rotate="${1:-0}"
  if [ "$AUTH_MODE" = "none" ]; then
    API_KEY=""
    rm -f "$TOKEN_FILE"
    return 0
  fi
  assert_safe_file "$TOKEN_FILE"
  if [ -n "${LLM_API_KEY:-}" ]; then
    if [[ ! "$LLM_API_KEY" =~ ^[a-zA-Z0-9._-]{16,256}$ ]]; then
      echo "[start] Error: LLM_API_KEY must be 16..256 chars of [a-zA-Z0-9._-]." >&2
      exit 1
    fi
    API_KEY="$LLM_API_KEY"
  elif [ "$force_rotate" -eq 0 ] && [ -s "$TOKEN_FILE" ]; then
    API_KEY="$(tr -d '\r\n' < "$TOKEN_FILE")"
    if [[ ! "$API_KEY" =~ ^[a-zA-Z0-9._-]{16,256}$ ]]; then
      API_KEY=""
    fi
  else
    API_KEY=""
  fi
  if [ -z "$API_KEY" ]; then
    API_KEY="$(python3 -c 'import secrets; print("sk-colab-" + secrets.token_hex(24))')"
  fi
  local tmp_tok
  tmp_tok="$(mktemp "${STATE_DIR}/.tok.${SESSION}.XXXXXX")"
  printf '%s\n' "$API_KEY" > "$tmp_tok"
  chmod 600 "$tmp_tok"
  mv -f "$tmp_tok" "$TOKEN_FILE"
}

if [ "$(uname -s)" = "Darwin" ] && command -v caffeinate >/dev/null 2>&1; then
  caffeinate -i -w $$ >/dev/null 2>&1 &
fi

printf '\n'
printf '%s╭──────────────────────────────────────────────────────────────────────╮%s\n' "$C_CYAN" "$C_RESET"
printf '%s│%s  %sColab Multi-LLM Launcher (Hardened)%s                                 %s│%s\n' \
  "$C_CYAN" "$C_RESET" "$C_BOLD" "$C_RESET" "$C_CYAN" "$C_RESET"
printf '%s╰──────────────────────────────────────────────────────────────────────╯%s\n' "$C_CYAN" "$C_RESET"
printf '  %s%-12s%s %s%s%s\n' "$C_DIM" "Profile" "$C_RESET" "$C_BOLD" "$PROFILE_NAME" "$C_RESET"
printf '  %s%-12s%s %s\n' "$C_DIM" "Session" "$C_RESET" "$SESSION"
printf '  %s%-12s%s %s%s%s%s\n' "$C_DIM" "GPU" "$C_RESET" "$C_CYAN" "$GPU_TYPE" "$C_RESET" "$([ "$HIGH_MEM" -eq 1 ] && echo " (--high-mem)" || true)"
printf '  %s%-12s%s %s\n' "$C_DIM" "Engine" "$C_RESET" "$ENGINE_TYPE"
printf '  %s%-12s%s %s\n' "$C_DIM" "Model" "$C_RESET" "$SERVED_MODEL"
printf '  %s%-12s%s %s\n' "$C_DIM" "Context" "$C_RESET" "$MODEL_CTX"
printf '  %s%-12s%s 127.0.0.1:%s\n' "$C_DIM" "Local Port" "$C_RESET" "$LOCAL_PORT"
printf '  %s%-12s%s %s\n' "$C_DIM" "API Auth" "$C_RESET" "$([ "$AUTH_MODE" = "token" ] && echo "Bearer token (0600)" || echo "disabled (--no-auth)")"

sleep_with_countdown() {
  local secs="$1" attempt="$2" frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' idx=0 rem="$secs"
  if [ "$LOCAL_IS_TTY" -eq 1 ]; then
    while [ "$rem" -gt 0 ]; do
      local f="${frames:$((idx % 10)):1}"
      printf '\r  %s%s%s %s busy (503). Next check (#%s) in %02ds... %s(Ctrl+C to stop)%s\033[K' \
        "$C_YELLOW" "$f" "$C_RESET" "$GPU_TYPE" "$attempt" "$rem" "$C_DIM" "$C_RESET"
      sleep 1; rem=$((rem - 1)); idx=$((idx + 1))
    done
    printf '\r\033[K'
  else
    printf '  %s busy (503). Waiting %ss before retry #%s...\n' "$GPU_TYPE" "$secs" "$attempt"
    sleep "$secs"
  fi
}

SESSION_NEWLY_CREATED=0
create_colab_session() {
  local attempt=1
  local base_delays=(30 45 60 90 120)
  local max_cap="${COLAB_WAIT_CAP:-120}"
  local custom_base="${COLAB_RETRY_BASE:-}"
  local max_attempts="${COLAB_MAX_ATTEMPTS:-0}"
  local -a new_args=(new -s "$SESSION" --gpu "$GPU_TYPE")
  [ "$HIGH_MEM" -eq 1 ] && new_args+=(--high-mem)

  printf '\n  %s▸%s Creating Colab %s session %s%s%s...\n' \
    "$C_YELLOW" "$C_RESET" "$GPU_TYPE" "$C_BOLD" "$SESSION" "$C_RESET"

  while true; do
    local out rc=0
    out="$(COLAB_CLI_ASSIGN_RETRIES=0 "$COLAB_BIN_RESOLVED" "${new_args[@]}" 2>&1)" || rc=$?

    if [ "$rc" -eq 0 ] && ! grep -qiE "Error:|Traceback|Service Unavailable|Allocation refused|Backend rejected" <<<"$out"; then
      assert_safe_file "$KNOWN_HOSTS_FILE"
      assert_safe_file "$ENDPOINT_FILE"
      rm -f "$KNOWN_HOSTS_FILE" "$ENDPOINT_FILE"
      SESSION_NEWLY_CREATED=1
      printf '  %s✓%s Colab %s session %s%s%s allocated (attempt #%s)\n' \
        "$C_GREEN" "$C_RESET" "$GPU_TYPE" "$C_BOLD" "$SESSION" "$C_RESET" "$attempt"
      return 0
    fi

    local clean_err
    clean_err="$(printf '%s\n' "$out" | sed -E '/^[╭│╰]/d' | tr '\n' ' ' | tr -s ' ')"

    if grep -qiE "Allocation refused|precondition failed|Backend rejected|TooManyAssignmentsError|Too Many Requests|Unauthorized|Forbidden|not entitled|no quota|insufficient|invalid_grant|token.*expired|HTTP[^0-9]*(401|403|429)" <<<"$clean_err"; then
      printf '\n  %s✗%s Colab rejected allocation (hard stop, not retrying):\n' "$C_YELLOW" "$C_RESET" >&2
      printf '%s\n' "$out" >&2
      return 1
    fi

    if [ "$WAIT_FOR_GPU" = "1" ] && grep -qiE "Service[[:space:]]*Unavailable|503|502|504|ReadTimeout|timed out|Temporary|capacity|Resource[[:space:]]*Exhausted" <<<"$clean_err"; then
      if [ "$max_attempts" -gt 0 ] && [ "$attempt" -ge "$max_attempts" ]; then
        printf '\n  %s✗%s Reached COLAB_MAX_ATTEMPTS=%s without available %s.\n' "$C_YELLOW" "$C_RESET" "$max_attempts" "$GPU_TYPE" >&2
        return 1
      fi
      local delay
      if [ -n "$custom_base" ]; then
        delay="$custom_base"
      else
        local idx=$((attempt - 1))
        [ "$idx" -ge "${#base_delays[@]}" ] && idx=$((${#base_delays[@]} - 1))
        delay="${base_delays[$idx]}"
        [ "$delay" -ge 30 ] && delay=$((delay + (RANDOM % 9) - 4))
      fi
      [ "$delay" -gt "$max_cap" ] && delay="$max_cap"
      [ "$delay" -lt 1 ] && delay=1
      attempt=$((attempt + 1))
      sleep_with_countdown "$delay" "$attempt"
      continue
    fi

    printf '\n  %s✗%s Failed to create Colab session:\n' "$C_YELLOW" "$C_RESET" >&2
    printf '%s\n' "$out" >&2
    return 1
  done
}

session_rc=0
session_check="$("$COLAB_BIN_RESOLVED" status -s "$SESSION" 2>&1)" || session_rc=$?
if [ "$session_rc" -ne 0 ] || grep -qiE "not found|no active sessions|does not exist" <<<"$session_check"; then
  create_colab_session
fi

printf '\n'
if status_out="$("$COLAB_BIN_RESOLVED" status -s "$SESSION" 2>&1)"; then
  sync_known_hosts_for_endpoint "$status_out" "$KNOWN_HOSTS_FILE" "$ENDPOINT_FILE"
  while IFS= read -r line; do
    [ -n "$line" ] && printf '  %s%s%s\n' "$C_DIM" "$line" "$C_RESET"
  done <<< "$status_out"
fi
if usage_out="$("$COLAB_BIN_RESOLVED" usage 2>&1)"; then
  while IFS= read -r line; do
    [ -n "$line" ] && printf '  %s%s%s\n' "$C_DIM" "$line" "$C_RESET"
  done <<< "$usage_out"
fi

API_KEY=""
ensure_api_token "$SESSION_NEWLY_CREATED"

REMOTE_SCRIPT_FILE="$(mktemp "${STATE_DIR}/.remote-provision.${SESSION}.XXXXXX")"
chmod 600 "$REMOTE_SCRIPT_FILE"
trap 'rm -f "$REMOTE_SCRIPT_FILE"' EXIT

# Pass secrets via 0600 stdin file assignments so they never appear in `ps aux` argv.
{
  printf 'REMOTE_API_KEY=%q\n' "$API_KEY"
  printf 'REMOTE_HF_TOKEN=%q\n' "$HF_LOCAL_TOKEN"
  printf 'EXTRA_ARGS_JSON=%q\n' "$EXTRA_ARGS_JSON"
} > "$REMOTE_SCRIPT_FILE"

cat >> "$REMOTE_SCRIPT_FILE" <<'REMOTE_EOF'
set -euo pipefail
umask 077

ENGINE_TYPE="$1"
HF_REPO="$2"
GGUF_QUANT="$3"
SERVED_MODEL="$4"
CTX="$5"
MAYA_MODEL="$6"
MAYA_REF="$7"
LLAMACPP_REF="$8"
MIN_DISK_GB="$9"
TRUST_REMOTE_CODE="${10}"
LOCAL_PORT="${11}"
IS_TTY="${12:-0}"
[ -n "${NO_COLOR:-}" ] && IS_TTY=0

if [ "$IS_TTY" -eq 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

cleanup_line() { [ "$IS_TTY" -eq 1 ] && printf '\r\033[K' || true; }
trap 'cleanup_line; exit 130' INT TERM
fmt_duration() { printf '%02d:%02d' $(($1 / 60)) $(($1 % 60)); }
step_header() { printf '\n%s[%s/5]%s %s%s%s\n' "$C_CYAN$C_BOLD" "$1" "$C_RESET" "$C_BOLD" "$2" "$C_RESET"; }
step_ok() { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$1"; }

fail_with_log() {
  local msg="$1" logfile="$2" lines="${3:-60}"
  cleanup_line
  printf '  %s✗ %s%s\n' "$C_RED" "$msg" "$C_RESET" >&2
  if [ -f "$logfile" ]; then
    printf 'Last %s lines of %s:\n' "$lines" "$logfile" >&2
    tail -n "$lines" "$logfile" >&2 || true
  fi
  exit 42
}

LAST_DURATION=0
run_with_spinner() {
  local label="$1" logfile="$2"; shift 2
  local t0=$SECONDS
  "$@" > "$logfile" 2>&1 &
  local pid=$! frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') idx=0
  if [ "$IS_TTY" -eq 1 ]; then
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r\033[K  %s%s%s %s %s%s%s' \
        "$C_CYAN" "${frames[$idx]}" "$C_RESET" "$label" "$C_DIM" "$(fmt_duration "$((SECONDS - t0))")" "$C_RESET"
      idx=$(( (idx + 1) % ${#frames[@]} )); sleep 0.15
    done
    printf '\r\033[K'
  else
    printf '  %s\n' "$label"
  fi
  local rc=0; wait "$pid" || rc=$?
  LAST_DURATION=$((SECONDS - t0))
  return "$rc"
}

export PATH="/usr/local/cuda/bin:/root/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
[ -n "$REMOTE_HF_TOKEN" ] && export HF_TOKEN="$REMOTE_HF_TOKEN"

step_header 1 "Checking GPU, free disk on /content, and base tools"
FREE_GB="$(df -BG --output=avail /content | tail -n 1 | tr -dc '0-9')"
if [ -n "$FREE_GB" ] && [ "$FREE_GB" -lt "$MIN_DISK_GB" ]; then
  printf '  %s✗ Insufficient disk space on /content: %s GB free, profile requires %s GB.%s\n' \
    "$C_RED" "$FREE_GB" "$MIN_DISK_GB" "$C_RESET" >&2
  exit 42
fi
GPU_INFO="$(nvidia-smi --query-gpu=name,memory.total,compute_cap --format=csv,noheader | head -n 1)"
COMPUTE_CAP="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader | head -n 1 | tr -d ' .')"
step_ok "GPU: ${GPU_INFO} | Disk free: ${FREE_GB} GB (min ${MIN_DISK_GB} GB)"

step_header 2 "Installing runtime (${ENGINE_TYPE})"
ensure_uv() {
  if ! command -v uv >/dev/null 2>&1; then
    pip -q install -U uv
  fi
}

if [ "$ENGINE_TYPE" = "llamacpp" ]; then
  install_llamacpp() {
    ensure_uv
    if ! command -v cmake >/dev/null 2>&1 || ! command -v ninja >/dev/null 2>&1; then
      apt-get -qq update
      apt-get -qq install -y ninja-build cmake build-essential
    fi
    uv pip install --system -q huggingface_hub
    if [ ! -x /content/llama.cpp/build/bin/llama-server ]; then
      rm -rf /content/llama.cpp
      mkdir -p /content/llama.cpp
      git -C /content/llama.cpp init -q
      git -C /content/llama.cpp remote add origin https://github.com/ggml-org/llama.cpp.git
      git -C /content/llama.cpp fetch --depth 1 origin "$LLAMACPP_REF"
      git -C /content/llama.cpp checkout -q --detach FETCH_HEAD
      cmake -G Ninja -S /content/llama.cpp -B /content/llama.cpp/build \
        -DCMAKE_BUILD_TYPE=Release \
        -DGGML_CUDA=ON \
        -DCMAKE_CUDA_ARCHITECTURES="$COMPUTE_CAP" \
        -DLLAMA_BUILD_TESTS=OFF \
        -DLLAMA_BUILD_EXAMPLES=OFF
      cmake --build /content/llama.cpp/build --target llama-server -j "$(nproc)"
    fi
  }
  if [ -x /content/llama.cpp/build/bin/llama-server ] && python3 -c "import huggingface_hub" 2>/dev/null; then
    step_ok "Cached llama-server"
  else
    run_with_spinner "Building llama-server (CUDA sm_${COMPUTE_CAP})..." /content/llm-install.log install_llamacpp || \
      fail_with_log "Failed to build llama-server." /content/llm-install.log 60
    step_ok "llama-server ready in $(fmt_duration "$LAST_DURATION")"
  fi

elif [ "$ENGINE_TYPE" = "vllm" ]; then
  install_vllm() {
    ensure_uv
    if [ ! -x /content/vllm-venv/bin/vllm ]; then
      uv venv /content/vllm-venv
      uv pip install --python /content/vllm-venv/bin/python -q vllm huggingface_hub
    fi
  }
  if [ -x /content/vllm-venv/bin/vllm ]; then
    step_ok "Cached vLLM venv"
  else
    run_with_spinner "Installing vLLM into /content/vllm-venv..." /content/llm-install.log install_vllm || \
      fail_with_log "Failed to install vLLM." /content/llm-install.log 60
    step_ok "vLLM ready in $(fmt_duration "$LAST_DURATION")"
  fi

elif [ "$ENGINE_TYPE" = "maya" ]; then
  install_maya_deps() {
    if ! command -v cmake >/dev/null 2>&1 || ! command -v ninja >/dev/null 2>&1; then
      apt-get -qq update
      apt-get -qq install -y aria2 ninja-build cmake build-essential
    fi
    if [ ! -f /content/project-maya/.maya_ref_ok ] || [ "$(cat /content/project-maya/.maya_ref_ok 2>/dev/null || true)" != "$MAYA_REF" ]; then
      rm -rf /content/project-maya
      mkdir -p /content/project-maya
      git -C /content/project-maya init -q
      git -C /content/project-maya remote add origin https://github.com/mw00/project-maya.git
      git -C /content/project-maya fetch --depth 1 origin "$MAYA_REF"
      git -C /content/project-maya checkout -q --detach FETCH_HEAD
      printf '%s\n' "$MAYA_REF" > /content/project-maya/.maya_ref_ok
    fi
  }
  run_with_spinner "Preparing Project Maya (${MAYA_REF})..." /content/llm-install.log install_maya_deps || \
    fail_with_log "Failed to fetch Project Maya." /content/llm-install.log 60
  step_ok "Project Maya checked out (${MAYA_REF})"
fi

step_header 3 "Preparing model weights"
mkdir -p /content/models

if [ "$ENGINE_TYPE" = "llamacpp" ]; then
  MODEL_DST="/content/models/$(printf '%s' "$SERVED_MODEL" | tr '/:' '__')"
  mkdir -p "$MODEL_DST"
  printf '  %s▸%s Downloading GGUF (%s : %s)...\n' "$C_CYAN" "$C_RESET" "$HF_REPO" "$GGUF_QUANT"
  dl_t0=$SECONDS
  env HF_XET_HIGH_PERFORMANCE=1 python3 - "$HF_REPO" "$GGUF_QUANT" "$MODEL_DST" "$IS_TTY" <<'PY'
import glob, inspect, os, re, sys

repo, quant, dst, is_tty = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
if not is_tty:
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"

from huggingface_hub import HfApi, snapshot_download

api = HfApi()
all_files = api.list_repo_files(repo_id=repo)
q_low = quant.lower()
ggufs = [f for f in all_files if f.lower().endswith(".gguf")]
mmproj = [f for f in ggufs if "mmproj" in os.path.basename(f).lower()]
# Prefer exact quant substring match in filename or parent folder
matched = [f for f in ggufs if q_low in f.lower() and f not in mmproj]
if not matched:
    raise RuntimeError(f"No GGUF matching quant {quant!r} in {repo}. Available sample: {ggufs[:10]}")

allow = sorted(set(matched + mmproj + ["*.json"]))
unsafe = ["*.pt", "*.pth", "*.bin", "*.pkl", "*.pickle", "*.ckpt", "*.so", "*.dll", "*.exe", "*.bat", "*.cmd", "*.sh"]
kwargs = {
    "repo_id": repo,
    "local_dir": dst,
    "allow_patterns": allow,
    "ignore_patterns": unsafe,
    "max_workers": 8,
}
if is_tty:
    try:
        from huggingface_hub.utils import tqdm as hf_tqdm
        class LiveTqdm(hf_tqdm):
            def __init__(self, *a, **kw):
                if kw.get("disable") is None:
                    kw["disable"] = False
                super().__init__(*a, **kw)
        if "tqdm_class" in inspect.signature(snapshot_download).parameters:
            kwargs["tqdm_class"] = LiveTqdm
    except Exception:
        pass

snapshot_download(**kwargs)

local_ggufs = sorted(glob.glob(os.path.join(dst, "**", "*.gguf"), recursive=True))
local_mmproj = [p for p in local_ggufs if "mmproj" in os.path.basename(p).lower()]
local_main = [p for p in local_ggufs if p not in local_mmproj]
if not local_main:
    raise RuntimeError(f"Downloaded GGUF missing in {dst}")

# Sort so shard -00001-of-NNNNN comes first
local_main.sort(key=lambda p: (0 if "-00001-of-" in p else 1, p))
main_path = local_main[0]
# Prefer F16/BF16 mmproj if multiple exist
mmproj_path = ""
if local_mmproj:
    local_mmproj.sort(key=lambda p: (0 if ("bf16" in p.lower() or "f16" in p.lower()) else 1, p))
    mmproj_path = local_mmproj[0]

with open(os.path.join(dst, ".selected_gguf"), "w") as f:
    f.write(main_path + "\n" + mmproj_path + "\n")
PY
  GGUF_MAIN="$(sed -n '1p' "${MODEL_DST}/.selected_gguf")"
  GGUF_MMPROJ="$(sed -n '2p' "${MODEL_DST}/.selected_gguf")"
  step_ok "GGUF ready in $(fmt_duration "$((SECONDS - dl_t0))"): $(basename "$GGUF_MAIN")"

elif [ "$ENGINE_TYPE" = "vllm" ]; then
  printf '  %s▸%s Pre-fetching %s (safetensors only)...\n' "$C_CYAN" "$C_RESET" "$HF_REPO"
  dl_t0=$SECONDS
  env HF_XET_HIGH_PERFORMANCE=1 /content/vllm-venv/bin/python - "$HF_REPO" "$IS_TTY" <<'PY'
import inspect, os, sys
from huggingface_hub import snapshot_download

repo, is_tty = sys.argv[1], sys.argv[2] == "1"
if not is_tty:
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
unsafe = ["*.pkl", "*.pickle", "*.ckpt", "*.so", "*.dll", "*.exe", "*.bat", "*.cmd", "*.sh"]
kwargs = {"repo_id": repo, "ignore_patterns": unsafe, "max_workers": 8}
if is_tty:
    try:
        from huggingface_hub.utils import tqdm as hf_tqdm
        class LiveTqdm(hf_tqdm):
            def __init__(self, *a, **kw):
                if kw.get("disable") is None:
                    kw["disable"] = False
                super().__init__(*a, **kw)
        if "tqdm_class" in inspect.signature(snapshot_download).parameters:
            kwargs["tqdm_class"] = LiveTqdm
    except Exception:
        pass
snapshot_download(**kwargs)
PY
  step_ok "Weights cached in $(fmt_duration "$((SECONDS - dl_t0))")"

elif [ "$ENGINE_TYPE" = "maya" ]; then
  cd /content/project-maya
  run_with_spinner "Running Project Maya setup for ${MAYA_MODEL}..." /content/maya-setup.log \
    bash ./maya.sh --setup --plain --yes --gpu 0 --context "$CTX" --model "$MAYA_MODEL" --models-dir /content/models --download-model --no-start || \
    fail_with_log "Project Maya setup failed for ${MAYA_MODEL}." /content/maya-setup.log 60
  step_ok "Project Maya setup finished in $(fmt_duration "$LAST_DURATION")"
fi

step_header 4 "Stopping any previous server and configuring auth"
pkill -f "/content/llama.cpp/build/bin/llama-server" 2>/dev/null || true
pkill -f "/content/vllm-venv/bin/vllm" 2>/dev/null || true
pkill -f "/content/project-maya/serve/server.py" 2>/dev/null || true
sleep 1

KEY_FILE="/content/llm-api.key"
rm -f "$KEY_FILE"
if [ -n "$REMOTE_API_KEY" ]; then
  printf '%s\n' "$REMOTE_API_KEY" > "$KEY_FILE"
  chmod 600 "$KEY_FILE"
fi
step_ok "Loopback bind 127.0.0.1:8090, CORS restricted to local port ${LOCAL_PORT}"

step_header 5 "Starting ${ENGINE_TYPE} server for ${SERVED_MODEL}"
if [ "$ENGINE_TYPE" = "llamacpp" ]; then
  python3 - "$GGUF_MAIN" "$GGUF_MMPROJ" "$SERVED_MODEL" "$CTX" "$EXTRA_ARGS_JSON" "$KEY_FILE" <<'PY' > /content/run-llm-server.sh
import json, shlex, sys
main_g, mmproj_g, alias, ctx, extra_json, key_file = sys.argv[1:]
extra = json.loads(extra_json)
cmd = [
    "/content/llama.cpp/build/bin/llama-server",
    "--model", main_g,
    "--alias", alias,
    "--host", "127.0.0.1",
    "--port", "8090",
    "--ctx-size", ctx,
]
if mmproj_g:
    cmd += ["--mmproj", mmproj_g]
if os.path.exists(key_file):
    cmd += ["--api-key-file", key_file]
cmd += extra
print("exec " + " ".join(shlex.quote(c) for c in cmd))
PY
  chmod 700 /content/run-llm-server.sh
  nohup bash /content/run-llm-server.sh > /content/llm-server.log 2>&1 < /dev/null &
  srv_pid=$!

elif [ "$ENGINE_TYPE" = "vllm" ]; then
  python3 - "$HF_REPO" "$SERVED_MODEL" "$CTX" "$TRUST_REMOTE_CODE" "$LOCAL_PORT" "$EXTRA_ARGS_JSON" <<'PY' > /content/run-llm-server.sh
import json, shlex, sys
repo, served, ctx, trust, lport, extra_json = sys.argv[1:]
extra = json.loads(extra_json)
origins = json.dumps([f"http://127.0.0.1:{lport}", f"http://localhost:{lport}"])
cmd = [
    "/content/vllm-venv/bin/vllm", "serve", repo,
    "--host", "127.0.0.1",
    "--port", "8090",
    "--served-model-name", served,
    "--max-model-len", ctx,
    "--allowed-origins", origins,
]
if trust == "1":
    cmd.append("--trust-remote-code")
cmd += extra
print("exec " + " ".join(shlex.quote(c) for c in cmd))
PY
  chmod 700 /content/run-llm-server.sh
  VLLM_API_KEY="$REMOTE_API_KEY" nohup bash /content/run-llm-server.sh > /content/llm-server.log 2>&1 < /dev/null &
  srv_pid=$!

elif [ "$ENGINE_TYPE" = "maya" ]; then
  MAYA_CFG="$(python3 - "$MAYA_MODEL" "$LOCAL_PORT" "$REMOTE_API_KEY" <<'PY'
import glob, json, os, sys
model, lport, api_key = sys.argv[1], sys.argv[2], sys.argv[3]
candidates = sorted(
    glob.glob("/content/project-maya/**/*.json", recursive=True) + glob.glob("/content/*.json"),
    key=lambda p: os.path.getmtime(p),
    reverse=True,
)
chosen = None
for c in candidates:
    b = os.path.basename(c)
    if b.startswith("maya") and model.split("-")[0] in b.lower():
        chosen = c
        break
if not chosen:
    for c in candidates:
        if os.path.basename(c).startswith("maya") and "package" not in c:
            chosen = c
            break
if not chosen:
    raise SystemExit("Could not locate generated Maya config JSON.")

data = json.loads(open(chosen, encoding="utf-8").read())
data["host"] = "127.0.0.1"
data["port"] = 8090
data["cors_origins"] = [f"http://127.0.0.1:{lport}", f"http://localhost:{lport}"]
if api_key:
    data["api_key"] = api_key
else:
    data.pop("api_key", None)

out = "/content/maya-llm.json"
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
print(out)
PY
)"
  STRATA_API_KEY="$REMOTE_API_KEY" nohup python3 /content/project-maya/serve/server.py \
    --engine maya --config "$MAYA_CFG" --host 127.0.0.1 --port 8090 \
    > /content/llm-server.log 2>&1 < /dev/null &
  srv_pid=$!
fi

printf '%s\n' "$srv_pid" > /content/llm-server.pid
chmod 600 /content/llm-server.pid /content/llm-server.log 2>/dev/null || true

probe_remote_models() {
  if [ -n "$REMOTE_API_KEY" ]; then
    curl -sf --config - http://127.0.0.1:8090/v1/models >/dev/null 2>&1 <<EOF
header = "Authorization: Bearer ${REMOTE_API_KEY}"
EOF
  else
    curl -sf http://127.0.0.1:8090/v1/models >/dev/null 2>&1
  fi
}

ready=0; t0=$SECONDS; last_probe=-1; last_log=0
frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏'); idx=0
[ "$IS_TTY" -eq 0 ] && printf '  Waiting for model load on 127.0.0.1:8090...\n'

while true; do
  elapsed=$((SECONDS - t0))
  if ! kill -0 "$srv_pid" 2>/dev/null; then
    fail_with_log "LLM server exited unexpectedly during startup." /content/llm-server.log 60
  fi
  [ "$elapsed" -ge 1200 ] && break
  if [ "$last_probe" -lt 0 ] || [ $((elapsed - last_probe)) -ge 2 ]; then
    last_probe=$elapsed
    if probe_remote_models; then
      ready=1; break
    fi
  fi
  if [ "$IS_TTY" -eq 1 ]; then
    printf '\r\033[K  %s%s%s Loading %s... %s%s%s' \
      "$C_CYAN" "${frames[$idx]}" "$C_RESET" "$SERVED_MODEL" "$C_DIM" "$(fmt_duration "$elapsed")" "$C_RESET"
    idx=$(( (idx + 1) % ${#frames[@]} )); sleep 0.2
  else
    if [ "$elapsed" -gt 0 ] && [ $((elapsed / 30)) -gt "$last_log" ]; then
      last_log=$((elapsed / 30))
      printf '  still loading... (%s)\n' "$(fmt_duration "$elapsed")"
    fi
    sleep 2
  fi
done

cleanup_line
unset REMOTE_API_KEY REMOTE_HF_TOKEN HF_TOKEN
if [ "$ready" -ne 1 ]; then
  fail_with_log "LLM server did not become ready within 1200s." /content/llm-server.log 60
fi
step_ok "Model ready in $(fmt_duration "$((SECONDS - t0))")"
REMOTE_EOF

run_remote_provision() {
  local max_ssh_tries=4 ssh_try=1 ssh_bin="${SSH_BIN:-ssh}" proxy_cmd
  proxy_cmd="$(ssh_proxy_quote "$COLAB_BIN_RESOLVED") ssh --proxy-mode -s $(ssh_proxy_quote "$SESSION") -i $(ssh_proxy_quote "$KEY")"

  while [ "$ssh_try" -le "$max_ssh_tries" ]; do
    local rc=0
    assert_safe_file "$KNOWN_HOSTS_FILE"
    "$ssh_bin" \
      -F /dev/null \
      -i "$KEY" \
      -o IdentitiesOnly=yes \
      -o ForwardAgent=no \
      -o ForwardX11=no \
      -o PermitLocalCommand=no \
      -o ClearAllForwardings=yes \
      -o GatewayPorts=no \
      -o "ProxyCommand=${proxy_cmd}" \
      -o StrictHostKeyChecking=accept-new \
      -o "UserKnownHostsFile=${KNOWN_HOSTS_FILE}" \
      -o ServerAliveInterval=20 \
      -o ServerAliveCountMax=6 \
      -o ConnectTimeout=25 \
      root@colab \
      "bash -s -- $(printf '%q ' "$ENGINE_TYPE" "$HF_REPO" "$GGUF_QUANT" "$SERVED_MODEL" "$MODEL_CTX" "$MAYA_MODEL" "$MAYA_REF" "$LLAMACPP_REF" "$MIN_DISK_GB" "$TRUST_REMOTE_CODE" "$LOCAL_PORT" "$LOCAL_IS_TTY")" \
      < "$REMOTE_SCRIPT_FILE" || rc=$?

    [ "$rc" -eq 0 ] && return 0
    if [ "$rc" -eq 42 ] || [ "$rc" -eq 130 ]; then
      return "$rc"
    fi

    if [ "$ssh_try" -lt "$max_ssh_tries" ]; then
      local st_rc=0 st_out
      st_out="$("$COLAB_BIN_RESOLVED" status -s "$SESSION" 2>&1)" || st_rc=$?
      if [ "$st_rc" -ne 0 ] || grep -qiE "not found|no active sessions|does not exist" <<<"$st_out"; then
        printf '\n  %s✗%s Colab session %s%s%s is no longer active.\n' \
          "$C_YELLOW" "$C_RESET" "$C_BOLD" "$SESSION" "$C_RESET" >&2
        if [ "$WAIT_FOR_GPU" = "1" ]; then
          create_colab_session
          ssh_try=$((ssh_try + 1))
          continue
        fi
        return 1
      fi
      sync_known_hosts_for_endpoint "$st_out" "$KNOWN_HOSTS_FILE" "$ENDPOINT_FILE"
      local wait_s=$((ssh_try * 5))
      printf '\n  %s▸%s SSH/WebSocket interrupted (rc=%s). Reconnecting (%s/%s) in %ss...\n' \
        "$C_YELLOW" "$C_RESET" "$rc" "$ssh_try" "$max_ssh_tries" "$wait_s" >&2
      sleep "$wait_s"
    fi
    ssh_try=$((ssh_try + 1))
  done

  printf '\n  %s✗%s Could not complete SSH provisioning after %s attempts.\n' "$C_YELLOW" "$C_RESET" "$max_ssh_tries" >&2
  printf '  If Colab VM is still running, stop billing with: %s/stop.sh %s %s\n' "$SCRIPT_DIR" "$SESSION" "$LOCAL_PORT" >&2
  return 1
}

run_remote_provision
rm -f "$REMOTE_SCRIPT_FILE"

if [ "$REGISTER_PI" -eq 1 ]; then
  python3 "${SCRIPT_DIR}/register-pi.py" "$PROFILE_FILE" --session "$SESSION" --port "$LOCAL_PORT" --ctx "$MODEL_CTX"
fi

assert_safe_file "$METAFILE"
META_TMP="$(mktemp "${STATE_DIR}/.meta.${SESSION}.${LOCAL_PORT}.XXXXXX")"
cat > "$META_TMP" <<EOF
PROFILE_NAME=${PROFILE_NAME}
GPU_TYPE=${GPU_TYPE}
ENGINE_TYPE=${ENGINE_TYPE}
MODEL_ID=${SERVED_MODEL}
MODEL_CTX=${MODEL_CTX}
PI_API=${PI_API}
AUTH_MODE=${AUTH_MODE}
EOF
chmod 600 "$META_TMP"
mv -f "$META_TMP" "$METAFILE"

export PROFILE_NAME GPU_TYPE ENGINE_TYPE MODEL_ID="$SERVED_MODEL" MODEL_CTX PI_API COLAB_AUTH_MODE="$AUTH_MODE"
exec "${SCRIPT_DIR}/tunnel.sh" "$SESSION" "$LOCAL_PORT" "$TUNNEL_MODE"
