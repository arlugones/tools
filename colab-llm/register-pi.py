#!/usr/bin/env python3
"""Safely register one or all colab-llm profiles in ~/.pi/agent/models.json."""
import argparse
import json
import os
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def resolve_profile(arg: str) -> Path:
    p = Path(arg)
    if p.is_file():
        return p
    for cand in (ROOT / "profiles" / f"{arg}.json", ROOT / "profiles" / arg):
        if cand.is_file():
            return cand
    raise SystemExit(f"Profile not found: {arg}")


def build_provider(profile: dict, session: str, port: int, ctx: int, state_dir: str) -> tuple[str, dict]:
    name = profile["name"]
    provider_id = f"colab-{name}"
    pi_api = profile.get("pi_api", "openai-completions")
    base_url = f"http://127.0.0.1:{port}" if pi_api == "anthropic-messages" else f"http://127.0.0.1:{port}/v1"
    token_path = f"{state_dir.rstrip('/')}/session-{session}.token"

    model_entry = {
        "id": profile.get("served_model_name", name),
        "name": f"{profile.get('served_model_name', name)} (Colab {profile['gpu']})",
        "reasoning": bool(profile.get("reasoning", False)),
        "input": profile.get("input", ["text"]),
        "contextWindow": ctx,
        "maxTokens": min(16384, max(4096, ctx // 4)),
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
    }
    provider_obj = {
        "baseUrl": base_url,
        "api": pi_api,
        "apiKey": f"!cat {token_path}",
        "models": [model_entry],
    }
    return provider_id, provider_obj


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("profile", nargs="?", help="Profile name or path to JSON")
    ap.add_argument("--all", action="store_true", help="Register all profiles in profiles/")
    ap.add_argument("--session", help="Override Colab session name (defaults to profile name)")
    ap.add_argument("--port", type=int, default=18100, help="Local tunnel port (default: 18100)")
    ap.add_argument("--ctx", type=int, help="Override contextWindow")
    ap.add_argument("--models-json", type=Path, default=Path.home() / ".pi" / "agent" / "models.json")
    args = ap.parse_args()

    if not args.all and not args.profile:
        ap.error("Provide a profile name/path or --all")

    state_dir = os.environ.get("COLAB_STATE_DIR", "~/.local/state/colab-llm")
    if state_dir.startswith(str(Path.home())):
        state_dir = "~" + state_dir[len(str(Path.home())):]

    profile_files = sorted((ROOT / "profiles").glob("*.json")) if args.all else [resolve_profile(args.profile)]
    models_path: Path = args.models_json.expanduser()
    if models_path.is_symlink():
        raise SystemExit(f"Security error: refusing to modify symlink {models_path}")

    models_path.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(models_path.parent, 0o700)
    except OSError:
        pass

    data: dict = {}
    if models_path.is_file():
        raw = models_path.read_text(encoding="utf-8").strip()
        if raw:
            data = json.loads(raw)
            bak = models_path.with_suffix(".json.bak")
            shutil.copy2(models_path, bak)
            os.chmod(bak, 0o600)

    providers = data.setdefault("providers", {})
    if not isinstance(providers, dict):
        raise SystemExit(f"Unsupported 'providers' format in {models_path}")

    added = []
    for pf in profile_files:
        prof = json.loads(pf.read_text(encoding="utf-8"))
        sess = args.session or prof["name"]
        ctx = args.ctx or int(prof["context"])
        pid, pobj = build_provider(prof, sess, args.port, ctx, state_dir)
        providers[pid] = pobj
        added.append((pid, pobj["models"][0]["id"], pobj["api"]))

    tmp = models_path.with_suffix(".json.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, models_path)
    os.chmod(models_path, 0o600)

    print(f"Registered {len(added)} provider(s) in {models_path}:")
    for pid, mid, api in added:
        print(f"  - {pid} ({api}): pi --provider {pid} --model {mid}")


if __name__ == "__main__":
    main()
