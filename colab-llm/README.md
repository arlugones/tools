# colab-llm — Hardened Multi-Model Launcher for Google Colab + `pi`

Reusable template for running LLMs and VLMs that exceed local 8 GB GPUs (such as an RTX 4060) on **Google Colab** (`L4` 24 GB, `A100` 40/80 GB, `G4` 96 GB + 176 GiB RAM) using `google-colab-cli` and an isolated SSH port-forward to `127.0.0.1`.

## Prerequisites

- **Google Colab** with Compute Units (`Google AI Pro`, `Google AI Ultra`, or `Colab Pro`).
- **`google-colab-cli`** installed and authenticated (`colab usage`).
- Local tools: `bash`, `ssh`, `ssh-keygen`, `curl`, `python3`.
- Optional: `export HF_TOKEN="hf_..."` when using gated repositories (`google/gemma-4-31B-it`, `meta-llama/Llama-3.2-*`).

## Included Profiles

Run `./start.sh --list` to inspect all bundled profiles:

| Profile | GPU | Engine | Model | Context |
|---|---|---|---|---|
| `gemma4-31b-l4` | `L4` (24 GB) | `llamacpp` | `lmstudio-community/gemma-4-31B-it-GGUF:Q4_K_M` | 32K |
| `gemma4-31b-g4` | `G4` (96 GB) | `vllm` | `google/gemma-4-31B-it` (BF16 + FP8 KV) | 131K |
| `qwen3.8-27b-l4` | `L4` (24 GB) | `llamacpp` | `unsloth/Qwen3.8-27B-GGUF:Q4_K_M` | 32K |
| `qwen3.8-27b-g4` | `G4` (96 GB) | `vllm` | `Qwen/Qwen3.8-27B-FP8` | 131K |
| `qwen3.8-flash-next-g4` | `G4` (96 GB + 176 GB RAM) | `llamacpp` | `AtomicChat/Qwen3.8-Flash-Next-GGUF:Q4_K_M` | 131K |
| `hy4-flash-g4` | `G4` (96 GB + 176 GB RAM) | `maya` | `tencent/Hy4-flash` (220B MoE) via Project Maya | 131K |
| `llama3.2-11b-l4` | `L4` (24 GB) | `vllm` | `meta-llama/Llama-3.2-11B-Vision-Instruct` (FP8) | 32K |
| `llama3.2-90b-g4` | `G4` (96 GB) | `vllm` | `RedHatAI/Llama-3.2-90B-Vision-Instruct-FP8-dynamic` | 65K |
| `kimi-dev-72b-g4` | `G4` (96 GB) | `vllm` | `moonshotai/Kimi-Dev-72B` (FP8) | 65K |
| `kimi-linear-48b-g4` | `G4` (96 GB) | `vllm` | `moonshotai/Kimi-Linear-48B-A3B-Instruct` (FP8) | 131K |

> **Why Kimi K3.1 Pro and flagship Hy4 (770B) are excluded:** Kimi K3.1 Pro is a 2.8T-parameter model (~1.56 TB in MXFP4) and Hy4 flagship is ~770B, both exceeding Colab G4's 236 GB ephemeral `/content` disk and 272 GB combined VRAM+RAM. Use `kimi-dev-72b-g4`, `kimi-linear-48b-g4`, or `hy4-flash-g4` (220B) instead.

## Quick Start with `pi`

1. **Register one (or all) profiles in `~/.pi/agent/models.json`:**

```bash
python3 register-pi.py gemma4-31b-l4
# or register every profile at once:
python3 register-pi.py --all
```

2. **Provision the Colab VM and leave the tunnel running in the background:**

```bash
./start.sh gemma4-31b-l4 --bg
```

Wait for **`READY (200 OK)`**.

3. **Launch `pi` in agentic mode inside any project:**

```bash
pi --provider colab-gemma4-31b-l4 --model gemma-4-31B-it-Q4_K_M
```

4. **Always stop the VM when done (Ctrl+C only closes a foreground tunnel):**

```bash
./stop.sh gemma4-31b-l4 18100
```

## Security Design

- All local state, PIDs, logs, `known_hosts`, and per-session Bearer tokens live under `~/.local/state/colab-llm` (`chmod 700`, `umask 077`), never `/tmp`.
- Metadata files are parsed strictly without `source` or `eval`.
- Remote servers bind exclusively to `127.0.0.1:8090` with restricted localhost CORS and random 256-bit Bearer authentication (`--no-auth` opts out).
- `API_KEY` and `HF_TOKEN` are never placed in CLI `argv` (passed via `0600` files / `stdin` / environment).
- SSH uses `-F /dev/null`, `ForwardAgent=no`, `GatewayPorts=no`, safe `ProxyCommand` quoting, and `StrictHostKeyChecking=accept-new`.
- `tunnel.sh` verifies `colab status -s` before connecting so `colab ssh --proxy-mode` never silently spins up a new billable VM after `stop.sh`.
