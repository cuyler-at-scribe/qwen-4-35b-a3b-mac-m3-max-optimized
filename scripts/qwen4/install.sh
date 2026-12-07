#!/usr/bin/env zsh
# Portable, idempotent setup for local Qwen4-35B-A3B on Apple Silicon via Sushi Cooler.
# Configures the optimized Sushi binary, pulls the right STQ quant for this Mac's RAM,
# installs ~/.local/bin launchers, and wires up Codex CLI, Claude Code CLI, and/or Pi CLI.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

PACK_TAG=""
PORT="${QWEN4_PORT:-8088}"
CTX_OVERRIDE=""
MAX_TOKENS_OVERRIDE=""
DISK_CACHE_OVERRIDE=""
MODEL_DIR_OVERRIDE=""
CLIENTS="auto"
SKIP_BUILD=0
SKIP_PULL=0
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: scripts/qwen4/install.sh [options]

Options:
  --pack <2.25bpw|3bpw|4bpw>   Override auto-selected Qwen4-35B-A3B quant pack
  --port <n>                   Local server port (default: 8088)
  --ctx-size <n>               Override default context window
  --max-tokens <n>             Override default max output tokens
  --prefix-cache-disk <size>   Override SSD prefix cache budget (e.g. 4GB, 10GB)
  --model-dir <path>           Use an existing downloaded model directory
  --clients <list>             auto (default), all, none, or comma-separated: claude,codex,pi
  --skip-build                 Skip fetching Zig / building MLX / compiling sushi
  --skip-pull                  Skip downloading the model pack (requires an existing pack)
  --dry-run                    Print detected hardware, chosen pack, and plan without modifying files
  -h, --help                   Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pack) PACK_TAG="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --ctx-size) CTX_OVERRIDE="$2"; shift 2 ;;
    --max-tokens) MAX_TOKENS_OVERRIDE="$2"; shift 2 ;;
    --prefix-cache-disk) DISK_CACHE_OVERRIDE="$2"; shift 2 ;;
    --model-dir) MODEL_DIR_OVERRIDE="$2"; shift 2 ;;
    --clients) CLIENTS="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --skip-pull) SKIP_PULL=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) print -u2 "Unknown option: $1"; usage; exit 2 ;;
  esac
done

log() { print -r -- "[qwen4-setup] $*"; }
die() { print -u2 -- "[qwen4-setup] ERROR: $*"; exit 1; }

# ── 1. Hardware & OS detection ───────────────────────────────────────────────
[[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]] || die "Apple Silicon macOS (arm64) is required."

MACOS_VER="$(sw_vers -productVersion)"
MACOS_MAJOR="${MACOS_VER%%.*}"
MACOS_REST="${MACOS_VER#*.}"
MACOS_MINOR="${MACOS_REST%%.*}"
if (( MACOS_MAJOR < 26 || (MACOS_MAJOR == 26 && MACOS_MINOR < 2) )); then
  die "macOS 26.2 or later is required (found macOS $MACOS_VER)."
fi

RAM_BYTES="$(sysctl -n hw.memsize)"
RAM_GB=$(( RAM_BYTES / 1073741824 ))
CHIP_NAME="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo 'Apple Silicon')"
GPU_CORES="$(LC_ALL=C ioreg -r -c AGXAccelerator 2>/dev/null | LC_ALL=C awk '/"gpu-core-count"/ {print $NF; exit}' || true)"
FREE_DISK_GB="$(df -g "$HOME" | awk 'NR==2 {print $4}')"

# ── 2. Auto-select quant pack & serving profile for this Mac's RAM ───────────
EXTRA_SERVER_FLAGS=()
if [[ -z "$PACK_TAG" ]]; then
  if (( RAM_GB <= 20 )); then
    PACK_TAG="2.25bpw"
  elif (( RAM_GB <= 28 )); then
    PACK_TAG="3bpw"
  else
    PACK_TAG="4bpw"
  fi
fi

case "$PACK_TAG" in
  2.25bpw)
    REPO_NAME="Qwen4-35B-A3B-Sushi-STQ-2.25bpw"
    DEFAULT_CTX=32768
    DEFAULT_MAX_TOKENS=16000
    DEFAULT_DISK_CACHE="4GB"
    DEFAULT_GDN=16
    if (( RAM_GB <= 20 )); then
      EXTRA_SERVER_FLAGS+=(--memory-budget-gb 10)
    fi
    NEED_DISK_GB=55
    ;;
  3bpw)
    REPO_NAME="Qwen4-35B-A3B-Sushi-STQ-3bpw"
    DEFAULT_CTX=32768
    DEFAULT_MAX_TOKENS=16000
    DEFAULT_DISK_CACHE="4GB"
    DEFAULT_GDN=16
    NEED_DISK_GB=60
    ;;
  4bpw)
    REPO_NAME="Qwen4-35B-A3B-Sushi-STQ-4bpw"
    if (( RAM_GB >= 64 )); then
      DEFAULT_CTX=262144
      DEFAULT_DISK_CACHE="10GB"
    else
      DEFAULT_CTX=131072
      DEFAULT_DISK_CACHE="4GB"
    fi
    DEFAULT_MAX_TOKENS=32768
    DEFAULT_GDN=32
    NEED_DISK_GB=65
    ;;
  *)
    die "Unsupported --pack '$PACK_TAG' (expected 2.25bpw, 3bpw, or 4bpw)."
    ;;
esac

CTX_SIZE="${CTX_OVERRIDE:-$DEFAULT_CTX}"
MAX_TOKENS="${MAX_TOKENS_OVERRIDE:-$DEFAULT_MAX_TOKENS}"
DISK_CACHE="${DISK_CACHE_OVERRIDE:-$DEFAULT_DISK_CACHE}"
if (( DEFAULT_GDN == 16 )); then
  EXTRA_SERVER_FLAGS+=(--qwen-gdn 16)
fi

SUSHI_MODELS_ROOT="${SUSHI_MODELS_DIR:-$HOME/.sushi/models}"
resolve_model_dir() {
  if [[ -n "$MODEL_DIR_OVERRIDE" ]]; then
    print -r -- "$MODEL_DIR_OVERRIDE"
    return
  fi
  local cand
  for cand in \
    "$SUSHI_MODELS_ROOT/beamster/$REPO_NAME" \
    "$SUSHI_MODELS_ROOT/$REPO_NAME" \
    "$REPO_ROOT/models/$REPO_NAME"
  do
    if [[ -f "$cand/config.json" ]]; then
      print -r -- "$cand"
      return
    fi
  done
  print -r -- "$SUSHI_MODELS_ROOT/beamster/$REPO_NAME"
}

MODEL_DIR="$(resolve_model_dir)"
SUSHI_BIN="$REPO_ROOT/zig-out/bin/sushi"
METALLIB="$REPO_ROOT/zig-out/lib/sushi.metallib"
INSTALL_ROOT="$HOME/.local/share/qwen4-35b-a3b"
BIN_DIR="$HOME/.local/bin"

# Determine which CLI clients to configure
WANT_CLAUDE=0
WANT_CODEX=0
WANT_PI=0
if [[ "$CLIENTS" == "auto" ]]; then
  command -v claude >/dev/null 2>&1 && WANT_CLAUDE=1
  if command -v codex >/dev/null 2>&1 || [[ -d "$HOME/.codex" ]]; then WANT_CODEX=1; fi
  if command -v pi >/dev/null 2>&1 || [[ -d "$HOME/.pi/agent" ]]; then WANT_PI=1; fi
elif [[ "$CLIENTS" == "all" ]]; then
  WANT_CLAUDE=1; WANT_CODEX=1; WANT_PI=1
elif [[ "$CLIENTS" != "none" ]]; then
  for c in ${(s:,:)CLIENTS}; do
    case "$c" in
      claude) WANT_CLAUDE=1 ;;
      codex)  WANT_CODEX=1 ;;
      pi)     WANT_PI=1 ;;
      *) die "Unknown client '$c' in --clients (expected claude, codex, pi, auto, all, none)." ;;
    esac
  done
fi

log "Hardware : $CHIP_NAME (${GPU_CORES:-?} GPU cores), ${RAM_GB} GB RAM, macOS $MACOS_VER, ${FREE_DISK_GB} GB disk free"
log "Pack     : qwen4-35b-a3b:${PACK_TAG} ($REPO_NAME)"
log "Profile  : port=$PORT ctx=$CTX_SIZE max_tokens=$MAX_TOKENS kv8 mtp+head_kv8 gdn=$DEFAULT_GDN disk_cache=$DISK_CACHE"
log "Model dir: $MODEL_DIR"
log "Clients  : claude=$WANT_CLAUDE codex=$WANT_CODEX pi=$WANT_PI"

if (( DRY_RUN )); then
  log "Dry run complete (no files modified)."
  exit 0
fi

# ── 3. Build optimized Sushi binary & precompiled sushi.metallib ─────────────
if (( ! SKIP_BUILD )); then
  if [[ -d "$REPO_ROOT/.metal-toolchain/bin" ]]; then
    export PATH="$REPO_ROOT/.metal-toolchain/bin:$PATH"
  fi
  if ! xcrun -f metal >/dev/null 2>&1; then
    die "xcrun metal not found. Install Xcode's Metal Toolchain via 'sudo xcodebuild -downloadComponent MetalToolchain' (or follow the no-sudo fallback in TEAM_SETUP.md), then re-run."
  fi
  if [[ ! -x "$REPO_ROOT/.zig-toolchain/zig" ]]; then
    log "Staging pinned Zig toolchain via scripts/fetch-zig.sh..."
    (cd "$REPO_ROOT" && ./scripts/fetch-zig.sh)
  fi
  export PATH="$REPO_ROOT/.zig-toolchain:$PATH"

  if [[ ! -f "$REPO_ROOT/lib/mlx/lib/libmlxc.dylib" ]]; then
    log "Initializing MLX submodules and building lib/mlx via scripts/build-mlx.sh..."
    (cd "$REPO_ROOT" && git submodule update --init --recursive && ./scripts/build-mlx.sh)
  fi

  log "Building ReleaseFast sushi binary and sushi.metallib..."
  (cd "$REPO_ROOT" && zig build -Doptimize=ReleaseFast)
fi

[[ -x "$SUSHI_BIN" ]] || die "sushi binary not found at $SUSHI_BIN (re-run without --skip-build)."
[[ -f "$METALLIB" ]]  || die "sushi.metallib not found at $METALLIB (re-run without --skip-build)."

# ── 4. Pull the model pack if not already downloaded ─────────────────────────
if (( ! SKIP_PULL )) && [[ ! -f "$MODEL_DIR/config.json" ]]; then
  if (( FREE_DISK_GB < NEED_DISK_GB )); then
    log "WARN: ${FREE_DISK_GB} GB free on $HOME; $REPO_NAME needs ~${NEED_DISK_GB} GB (includes the 38 GB SSD-resident n-gram table)."
  fi
  log "Pulling qwen4-35b-a3b:${PACK_TAG} via sushi pull..."
  "$SUSHI_BIN" pull "qwen4-35b-a3b:${PACK_TAG}"
  MODEL_DIR="$(resolve_model_dir)"
fi

[[ -f "$MODEL_DIR/config.json" ]] || die "Model pack not found at $MODEL_DIR (run '$SUSHI_BIN pull qwen4-35b-a3b:${PACK_TAG}' or pass --model-dir)."

# ── 5. Write installation.json & portable ~/.local/bin launchers ─────────────
mkdir -p "$INSTALL_ROOT/kv-cache" "$BIN_DIR"
cp -f "$REPO_ROOT/src/assets/codex_model_instructions.md" "$INSTALL_ROOT/codex-model-instructions.md"

python3 - "$INSTALL_ROOT/installation.json" \
  "$REPO_ROOT" "$SUSHI_BIN" "$METALLIB" "$MODEL_DIR" "$REPO_NAME" "$PACK_TAG" \
  "$PORT" "$CTX_SIZE" "$MAX_TOKENS" "$DISK_CACHE" "$CHIP_NAME" "$RAM_GB" \
  "${EXTRA_SERVER_FLAGS[@]}" <<'PY'
import json, sys
from pathlib import Path

out_path = Path(sys.argv[1])
repo_root, sushi_bin, metallib, model_dir, repo_name, pack_tag = sys.argv[2:8]
port, ctx_size, max_tokens = int(sys.argv[8]), int(sys.argv[9]), int(sys.argv[10])
disk_cache, chip_name, ram_gb = sys.argv[11], sys.argv[12], int(sys.argv[13])
extra_flags = sys.argv[14:]

data = {
    "active_model": {
        "repo": f"beamster/{repo_name}",
        "pack_tag": pack_tag,
        "path": model_dir,
        "quant": f"STQ {pack_tag}",
    },
    "runtime": {
        "name": "Sushi Cooler",
        "repo_root": repo_root,
        "executable": sushi_bin,
        "metallib": metallib,
        "hardware": f"{chip_name} ({ram_gb}GB)",
    },
    "server": {
        "provider_id": "qwen4-local",
        "model_alias": "qwen4-35b-a3b",
        "host": "127.0.0.1",
        "port": port,
        "context_size": ctx_size,
        "max_tokens": max_tokens,
        "prefix_cache_disk": disk_cache,
        "extra_flags": extra_flags,
        "input_modalities": ["text", "image"],
        "kv_format": "kv8",
        "mtp_head_kv_quant": True,
        "default_sampling": {
            "temperature": 1.0,
            "top_p": 0.95,
            "top_k": 20,
            "min_p": 0.0,
            "presence_penalty": 0.0,
            "repetition_penalty": 1.0,
        },
    },
}
out_path.write_text(json.dumps(data, indent=2) + "\n")
PY

cat > "$BIN_DIR/qwen4-35b-server" <<'EOF'
#!/usr/bin/env zsh
set -euo pipefail

QWEN4_ROOT="$HOME/.local/share/qwen4-35b-a3b"
INSTALL_JSON="$QWEN4_ROOT/installation.json"
[[ -f "$INSTALL_JSON" ]] || { print -u2 "Missing $INSTALL_JSON — run scripts/qwen4/install.sh first."; exit 1; }

eval "$(python3 - "$INSTALL_JSON" <<'PY'
import json, shlex, sys
d = json.load(open(sys.argv[1]))
rt, srv, mdl = d["runtime"], d["server"], d["active_model"]
print(f"CFG_BIN={shlex.quote(rt['executable'])}")
print(f"CFG_MODEL={shlex.quote(mdl['path'])}")
print(f"CFG_HOST={shlex.quote(srv.get('host', '127.0.0.1'))}")
print(f"CFG_PORT={shlex.quote(str(srv.get('port', 8088)))}")
print(f"CFG_CTX={shlex.quote(str(srv.get('context_size', 131072)))}")
print(f"CFG_MAX_TOK={shlex.quote(str(srv.get('max_tokens', 32768)))}")
print(f"CFG_DISK={shlex.quote(str(srv.get('prefix_cache_disk', '4GB')))}")
extra = " ".join(shlex.quote(x) for x in srv.get("extra_flags", []))
print(f"CFG_EXTRA=({extra})")
PY
)"

SUSHI_BIN="${QWEN4_SUSHI_BIN:-$CFG_BIN}"
MODEL_DIR="${QWEN4_MODEL_DIR:-$CFG_MODEL}"
QWEN4_HOST="${QWEN4_HOST:-$CFG_HOST}"
QWEN4_PORT="${QWEN4_PORT:-$CFG_PORT}"

[[ -x "$SUSHI_BIN" ]] || { print -u2 "sushi binary not found at $SUSHI_BIN"; exit 1; }
[[ -d "$MODEL_DIR" ]] || { print -u2 "Model directory not found at $MODEL_DIR"; exit 1; }
if /usr/sbin/lsof -nP -iTCP:"$QWEN4_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  print -u2 "Port $QWEN4_PORT is already in use."
  exit 1
fi

mkdir -p "$QWEN4_ROOT/kv-cache"
export SUSHI_PREFIX_CACHE_DIR="${QWEN4_CACHE_DIR:-$QWEN4_ROOT/kv-cache}"
print -r -- "$$" > "$QWEN4_ROOT/server.pid"

exec "$SUSHI_BIN" serve \
  --model "$MODEL_DIR" \
  --host "$QWEN4_HOST" \
  --port "$QWEN4_PORT" \
  --mtp --kv-quant 8 --mtp-head-kv-quant \
  --ctx-size "${QWEN4_CONTEXT_SIZE:-$CFG_CTX}" \
  --max-tokens "${QWEN4_MAX_TOKENS:-$CFG_MAX_TOK}" \
  --temp 1.0 --top-p 0.95 --top-k 20 \
  --prefix-cache-disk "${QWEN4_PREFIX_CACHE_DISK:-$CFG_DISK}" \
  --no-update-check \
  "${CFG_EXTRA[@]}" \
  "$@"
EOF
chmod +x "$BIN_DIR/qwen4-35b-server"

cat > "$BIN_DIR/qwen4-35b-stop" <<'EOF'
#!/usr/bin/env python3
import os
from pathlib import Path
import signal
import subprocess

root = Path.home() / ".local/share/qwen4-35b-a3b"
pidfile = root / "server.pid"
if not pidfile.exists():
    raise SystemExit("No Qwen4-35B server PID is recorded.")

pid = int(pidfile.read_text().strip())
if pid <= 0:
    raise SystemExit("Invalid Qwen4-35B server PID.")

result = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True)
command = result.stdout.strip()
if result.returncode or ("/sushi serve " not in command and not command.endswith("/sushi serve")):
    raise SystemExit("Recorded PID is no longer the Qwen4-35B sushi server; no process was stopped.")

os.kill(pid, signal.SIGTERM)
import time
for _ in range(100):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        break
    time.sleep(0.1)
pidfile.unlink(missing_ok=True)
print("Stopped the Qwen4-35B-A3B sushi server.")
EOF
chmod +x "$BIN_DIR/qwen4-35b-stop"

# ── 6. Configure Claude Code CLI wrapper ─────────────────────────────────────
if (( WANT_CLAUDE )); then
  cat > "$BIN_DIR/claude-qwen4" <<'EOF'
#!/usr/bin/env zsh
set -euo pipefail

QWEN4_ROOT="$HOME/.local/share/qwen4-35b-a3b"
INSTALL_JSON="$QWEN4_ROOT/installation.json"
CFG_PORT=8088; CFG_CTX=131072; CFG_MAX_TOK=32768; CFG_MODEL="qwen4-35b-a3b"
if [[ -f "$INSTALL_JSON" ]]; then
  eval "$(python3 - "$INSTALL_JSON" <<'PY'
import json, shlex, sys
srv = json.load(open(sys.argv[1])).get("server", {})
print(f"CFG_PORT={shlex.quote(str(srv.get('port', 8088)))}")
print(f"CFG_CTX={shlex.quote(str(srv.get('context_size', 131072)))}")
print(f"CFG_MAX_TOK={shlex.quote(str(srv.get('max_tokens', 32768)))}")
print(f"CFG_MODEL={shlex.quote(str(srv.get('model_alias', 'qwen4-35b-a3b')))}")
PY
  )"
fi

QWEN4_PORT="${QWEN4_PORT:-$CFG_PORT}"
MODEL_NAME="${QWEN4_MODEL_NAME:-$CFG_MODEL}"

EXTRA_ARGS=()
PASSTHROUGH=()
for arg in "$@"; do
  if [[ "$arg" == "--no-mcp" ]]; then
    EXTRA_ARGS+=(--strict-mcp-config --mcp-config '{"mcpServers":{}}')
  else
    PASSTHROUGH+=("$arg")
  fi
done

export ANTHROPIC_BASE_URL="http://127.0.0.1:${QWEN4_PORT}"
export ANTHROPIC_API_KEY=""
export ANTHROPIC_AUTH_TOKEN="${QWEN4_API_KEY:-local-qwen4}"
export CLAUDE_CODE_ATTRIBUTION_HEADER=0
export ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL_NAME"
export ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL_NAME"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL_NAME"
export CLAUDE_CODE_SUBAGENT_MODEL="$MODEL_NAME"
export CLAUDE_CODE_MAX_OUTPUT_TOKENS="${QWEN4_MAX_TOKENS:-$CFG_MAX_TOK}"
export CLAUDE_CODE_MAX_CONTEXT_TOKENS="${QWEN4_CONTEXT_SIZE:-$CFG_CTX}"
export CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK=1
export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
export API_TIMEOUT_MS=3600000
export CLAUDE_STREAM_FIRST_BYTE_TIMEOUT_MS=1800000
export CLAUDE_STREAM_IDLE_TIMEOUT_MS=1800000
export CLAUDE_BYTE_STREAM_IDLE_TIMEOUT_MS=1800000

exec claude --model "$MODEL_NAME" "${EXTRA_ARGS[@]}" "${PASSTHROUGH[@]}"
EOF
  chmod +x "$BIN_DIR/claude-qwen4"
  log "Installed Claude Code launcher: $BIN_DIR/claude-qwen4 (supports --no-mcp for lean runs)"
fi

# ── 7. Configure Codex CLI (lean CODEX_HOME + native profile) ────────────────
if (( WANT_CODEX )); then
  mkdir -p "$INSTALL_ROOT/codex"
  cat > "$INSTALL_ROOT/codex/config.toml" <<EOF
# Dedicated lightweight CODEX_HOME for local Sushi Qwen4-35B-A3B (codex-qwen4).
model = "qwen4-35b-a3b"
model_provider = "qwen4-local"
model_context_window = $CTX_SIZE
model_reasoning_effort = "high"
model_instructions_file = "$INSTALL_ROOT/codex-model-instructions.md"
web_search = "disabled"

[model_providers.qwen4-local]
name = "Qwen4 35B-A3B (Local Sushi)"
base_url = "http://127.0.0.1:$PORT/v1"
wire_api = "responses"
EOF

  cat > "$BIN_DIR/codex-qwen4" <<'EOF'
#!/usr/bin/env zsh
set -euo pipefail

export CODEX_HOME="${QWEN4_CODEX_HOME:-$HOME/.local/share/qwen4-35b-a3b/codex}"
CODEX_BIN="$(command -v codex || true)"
if [[ -z "$CODEX_BIN" ]]; then
  for app in "/Applications/ChatGPT.app" "/Applications/Codex.app" "$HOME/Applications/ChatGPT.app" "$HOME/Applications/Codex.app"; do
    if [[ -x "$app/Contents/Resources/codex" ]]; then
      CODEX_BIN="$app/Contents/Resources/codex"
      break
    fi
  done
fi
[[ -n "$CODEX_BIN" ]] || { print -u2 "codex CLI not found on PATH"; exit 127; }

if [[ -n "${QWEN4_PORT:-}" ]]; then
  exec "$CODEX_BIN" -c "model_providers.qwen4-local.base_url=\"http://127.0.0.1:${QWEN4_PORT}/v1\"" "$@"
fi
exec "$CODEX_BIN" "$@"
EOF
  chmod +x "$BIN_DIR/codex-qwen4"

  # Also create Codex 0.174+ named profile (~/.codex/qwen4-local.config.toml) without modifying ~/.codex/config.toml
  if [[ -d "$HOME/.codex" ]]; then
    NODE_REPL_BLOCK=""
    if [[ -f "$HOME/.codex/config.toml" ]] && grep -q '^\[mcp_servers\.node_repl\]' "$HOME/.codex/config.toml"; then
      NODE_REPL_BLOCK=$'\n# Avoid duplicate unqualified `js`/`js_reset` names alongside mcp__cua_repl\n[mcp_servers.node_repl]\nenabled = false\n'
    fi
    cat > "$HOME/.codex/qwen4-local.config.toml" <<EOF
# Codex CLI named profile: codex -p qwen4-local
model = "qwen4-35b-a3b"
model_provider = "qwen4-local"
model_context_window = $CTX_SIZE
model_reasoning_effort = "high"
model_instructions_file = "$INSTALL_ROOT/codex-model-instructions.md"
web_search = "disabled"

[model_providers.qwen4-local]
name = "Qwen4 35B-A3B (Local Sushi)"
base_url = "http://127.0.0.1:$PORT/v1"
wire_api = "responses"
$NODE_REPL_BLOCK
EOF
    log "Configured Codex CLI: $BIN_DIR/codex-qwen4 (lean) and 'codex -p qwen4-local' (~/.codex/qwen4-local.config.toml)"
  else
    log "Configured Codex CLI: $BIN_DIR/codex-qwen4 (lean)"
  fi
fi

# ── 8. Configure Pi CLI (~/.pi/agent/models.json + settings.json) ────────────
if (( WANT_PI )); then
  PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
  mkdir -p "$PI_AGENT_DIR"
  STAMP="$(date +%Y%m%d-%H%M%S)"
  [[ -f "$PI_AGENT_DIR/models.json" ]]   && cp "$PI_AGENT_DIR/models.json"   "$PI_AGENT_DIR/models.json.bak-qwen4-$STAMP"
  [[ -f "$PI_AGENT_DIR/settings.json" ]] && cp "$PI_AGENT_DIR/settings.json" "$PI_AGENT_DIR/settings.json.bak-qwen4-$STAMP"

  python3 - "$PI_AGENT_DIR" "$PORT" "$CTX_SIZE" "$MAX_TOKENS" "$PACK_TAG" "$CHIP_NAME" "$RAM_GB" "$MODEL_DIR" <<'PY'
import hashlib, json, os, shutil, sys
from pathlib import Path

pi_dir = Path(sys.argv[1])
port, ctx, max_tok = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
pack_tag, chip_name, ram_gb, model_dir = sys.argv[5], sys.argv[6], int(sys.argv[7]), Path(sys.argv[8])

short_chip = chip_name.replace("Apple ", "").strip()
hw_label = f"{short_chip} {ram_gb}GB"

models_path = pi_dir / "models.json"
models = json.loads(models_path.read_text()) if models_path.exists() else {}
providers = models.setdefault("providers", {})
entry = {
    "id": "qwen4-35b-a3b",
    "name": f"Qwen4 35B-A3B — Sushi STQ {pack_tag} ({short_chip})",
    "reasoning": True,
    "thinkingLevelMap": {
        "off": "off",
        "minimal": None,
        "low": "low",
        "medium": None,
        "high": "high",
        "xhigh": "xhigh",
        "max": None,
    },
    "input": ["text", "image"],
    "contextWindow": ctx,
    "maxTokens": max_tok,
    "samplingParams": {
        "temperature": 1.0,
        "top_p": 0.95,
        "top_k": 20,
        "min_p": 0.0,
        "presence_penalty": 0.0,
        "repetition_penalty": 1.0,
    },
    "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
    "compat": {
        "supportsStore": False,
        "supportsDeveloperRole": False,
        "supportsFinishReason": True,
        "maxTokensField": "max_tokens",
        "requiresToolResultName": False,
        "requiresAssistantAfterToolResult": False,
        "requiresThinkingAsText": False,
        "requiresReasoningContentOnAssistantMessages": False,
        "supportsStrictMode": False,
        "supportsOpenAIGrammarTools": False,
        "supportsLongCacheRetention": False,
        "sendSessionAffinityHeaders": False,
        "supportsReasoningEffort": True,
        "supportsUsageInStreaming": True,
        "thinkingFormat": "openai",
    },
    "pickerGroup": "local",
    "pickerProviderOrder": 2,
    "pickerOrder": 1,
    "pickerName": "qwen4 35b a3b",
    "pickerColors": [{"chars": 13, "fg": "#F1EFE9", "bg": "#6366F1"}],
    "pickerHardware": hw_label,
    "pickerParams": {"total": 35, "active": 3},
}
providers["qwen4-local"] = {
    "baseUrl": f"http://127.0.0.1:{port}/v1",
    "api": "openai-completions",
    "apiKey": "local",
    "models": [entry],
}
models_path.write_text(json.dumps(models, indent=2) + "\n")

settings_path = pi_dir / "settings.json"
settings = json.loads(settings_path.read_text()) if settings_path.exists() else {}
model_key = "qwen4-local/qwen4-35b-a3b"
if isinstance(settings.get("enabledModels"), list):
    if model_key not in settings["enabledModels"]:
        settings["enabledModels"].append(model_key)
settings.setdefault("modelThinkingLevels", {})[model_key] = "high"
reserve = min(16384, max(4096, ctx // 8))
keep_recent = min(20000, max(8192, ctx // 4))
settings.setdefault("compaction", {}).setdefault("modelOverrides", {})[model_key] = {
    "reserveTokens": reserve,
    "keepRecentTokens": keep_recent,
}
settings_path.write_text(json.dumps(settings, indent=2) + "\n")

# Optional: register tokenizer if PI_TOKENIZER_SPEED_CONFIG is active and writable
tok_cfg_env = os.environ.get("PI_TOKENIZER_SPEED_CONFIG")
tok_src = model_dir / "tokenizer.json"
if tok_cfg_env and tok_src.is_file():
    tok_cfg_path = Path(os.path.expanduser(tok_cfg_env))
    if tok_cfg_path.is_file():
        tok_cfg = json.loads(tok_cfg_path.read_text())
        tok_dst = tok_cfg_path.parent / "tokenizers" / "qwen4-35b-a3b" / "tokenizer.json"
        tok_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(tok_src, tok_dst)
        raw = tok_dst.read_bytes()
        tok_cfg.setdefault("models", {})[model_key] = {
            "repo": f"beamster/Qwen4-35B-A3B-Sushi-STQ-{pack_tag}",
            "bytes": len(raw),
            "file": "tokenizers/qwen4-35b-a3b/tokenizer.json",
            "type": "huggingface",
            "nameIncludes": "Qwen4 35B",
            "sha256": hashlib.sha256(raw).hexdigest(),
        }
        tok_cfg_path.write_text(json.dumps(tok_cfg, indent=2) + "\n")
PY
  log "Configured Pi CLI: qwen4-local/qwen4-35b-a3b in $PI_AGENT_DIR"
fi

# ── 9. Summary & PATH check ──────────────────────────────────────────────────
case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) log "NOTE: Add $BIN_DIR to your PATH (e.g. export PATH=\"\$HOME/.local/bin:\$PATH\" in ~/.zshrc)." ;;
esac

log "Done! Next steps:"
log "  1. Start server : qwen4-35b-server  (stop anytime with qwen4-35b-stop)"
(( WANT_CLAUDE )) && log "  2. Claude Code  : claude-qwen4  (or: claude-qwen4 --no-mcp)"
(( WANT_CODEX  )) && log "  3. Codex CLI    : codex-qwen4   (or: codex -p qwen4-local)"
(( WANT_PI     )) && log "  4. Pi CLI       : pi --provider qwen4-local --model qwen4-35b-a3b"
log "  Verify end-to-end: $SCRIPT_DIR/verify.sh"
