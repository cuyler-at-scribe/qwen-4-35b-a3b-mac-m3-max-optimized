# Team Setup Guide — Local Qwen4-35B-A3B on Apple Silicon (Sushi Cooler)

This fork of [Sushi](README.md) adds Apple Silicon SIMD & Cooler optimizations for **`Qwen4-35B-A3B`** (`qwen4_moe`) — measured at **+37–50% faster MTP decode**, **+17–60% faster prefill**, **2–3.7× faster prefix cache save/restore**, and **~225–286 MB lower static GPU footprint** on a **30-core, 36 GB M3 Max** — while remaining bit-exact (`0.000000` KLD on `kv16`) and compatible across M1–M5 Macs.

> **Hardware tuning note:** Kernel, MTP cost-surface, and chunk-sizing tuning in this fork was profiled and benchmarked specifically on a **30-core, 36 GB M3 Max** (Apple9, SIMD-only). Other Apple Silicon Macs (M2/M4/M5, 16–256 GB) remain fully compatible and automatically benefit from the shared and SIMD/Cooler wins where applicable, but were not individually profiled or tuned on hardware.

## Fastest Path: Hand This File to Your Coding Agent

Point your existing **Claude Code**, **Codex**, **Pi**, or **Cursor** agent at this repo with:

> Read `TEAM_SETUP.md` in this repo and set up local `Qwen4-35B-A3B` on my Mac — build Sushi, pull the right quant for my RAM, wire up whichever of Codex / Claude Code / Pi I have installed, and run the verification script.

Or run the one-command installer yourself:

```zsh
./scripts/qwen4/install.sh
./scripts/qwen4/verify.sh
```

---

## Agent Playbook (Step-by-Step Instructions for an AI Setup Agent)

Follow these steps in order. Never hardcode usernames or `/Users/<name>` paths — use `$HOME` and repo-relative paths everywhere. Never overwrite or break the user's existing Anthropic / OpenAI cloud configs.

### Step 1 — Inspect the Machine & Prerequisites

Run a quick preflight:

```zsh
uname -m                                      # must be arm64 (Apple Silicon)
sw_vers -productVersion                       # must be macOS 26.2+
echo "RAM_GB=$(( $(sysctl -n hw.memsize) / 1073741824 ))"
sysctl -n machdep.cpu.brand_string
LC_ALL=C ioreg -r -c AGXAccelerator | LC_ALL=C awk '/"gpu-core-count"/ {print "GPU_CORES="$NF; exit}'
df -h "$HOME"                                 # need ~55-65 GB free for Qwen4-35B-A3B
xcrun -f metal || echo "MISSING_METAL_TOOLCHAIN"
which claude codex pi || true
```

**Requirements & common snags:**
- **macOS 26.2+** on **Apple Silicon (M1/M2/M3/M4/M5)**.
- **Disk space:** `Qwen4-35B-A3B` packs include a **38.1 GiB BF16 n-gram PLE table** that stays on SSD (never loaded into RAM), so total download size is **~50–57 GiB** depending on quant. Check `df -h "$HOME"` before pulling.
- **Metal Toolchain (`xcrun metal`):** Required to compile `zig-out/lib/sushi.metallib`.
  - Standard install: `sudo xcodebuild -downloadComponent MetalToolchain` (or install via Xcode → Settings → Components → Metal Toolchain).
  - If the user lacks `sudo`, ask them to install Metal Toolchain from Xcode's Components UI, or check whether an alternate Xcode/toolchain is already mounted.
- **Homebrew `webp`** (`brew install webp`) is needed if linking fails on `libwebp`.

### Step 2 — Pick the Right Quant Pack for This Mac

`scripts/qwen4/install.sh` picks automatically from `hw.memsize`, or you can pass `--pack <tag>`:

| Mac Unified RAM | Recommended Pack (`sushi pull`) | Resident GPU Footprint | Default Context / Flags | Notes |
|---|---|---:|---|---|
| **16 GB** | `qwen4-35b-a3b:2.25bpw` | ~10 GB (streamed) | `32k` ctx, `--memory-budget-gb 10 --qwen-gdn 16` | Experts stream from SSD; best fit for 16 GB |
| **24 GB** | `qwen4-35b-a3b:3bpw` | ~15 GB | `32k` ctx, `--qwen-gdn 16` | Fully resident on 24 GB |
| **32–48 GB** (e.g. 36 GB M3 Max) | `qwen4-35b-a3b:4bpw` | ~20.6 GB | `131k` ctx, `kv8`, `--mtp-head-kv-quant`, f32 GDN | Highest quality (`KLD 0.0499`); auto-picks `chunk=4096` |
| **64+ GB** | `qwen4-35b-a3b:4bpw` | ~20.6 GB | `262k` ctx, `kv8`, `--mtp-head-kv-quant`, `10GB` disk cache | Effortless headroom; 64–96 GB Macs can also explore `qwen3.8-flash-next` (`sushi list`) |

> **Optional macOS wired-memory tuning (for tight Macs):** macOS caps wired GPU memory below total RAM by default. If Sushi reports a tight Metal ceiling, see [docs/usage.md](docs/usage.md#recommended-launch) for the optional `sudo sysctl iogpu.wired_limit_mb=...` command.

### Step 3 — Run the Automated Installer

From the root of this repository:

```zsh
./scripts/qwen4/install.sh
```

What `install.sh` does (idempotently — safe to re-run):
1. Stages the pinned Zig toolchain (`./scripts/fetch-zig.sh` → `.zig-toolchain/`).
2. Initializes `lib/mlx-src` + `lib/mlxc-src` submodules and builds `lib/mlx` (`./scripts/build-mlx.sh`) if absent.
3. Builds **`zig build -Doptimize=ReleaseFast`** (compiles `zig-out/bin/sushi` and `zig-out/lib/sushi.metallib` — **always `ReleaseFast`**, never bare Debug `zig build`).
4. Pulls the chosen `qwen4-35b-a3b:<tag>` pack into `~/.sushi/models/beamster/...` via `sushi pull` (reuses an existing download if already present).
5. Writes `~/.local/share/qwen4-35b-a3b/installation.json` and installs portable, `$HOME`-based launchers in `~/.local/bin/`:
   - `qwen4-35b-server` & `qwen4-35b-stop`
   - `claude-qwen4` (if `claude` is installed or `--clients` includes `claude`)
   - `codex-qwen4` + `~/.codex/qwen4-local.config.toml` (if `codex` or `~/.codex` exists or `--clients` includes `codex`)
6. Merges `qwen4-local/qwen4-35b-a3b` into `~/.pi/agent/models.json` and `settings.json` (if `pi` or `~/.pi/agent` exists or `--clients` includes `pi`), backing up existing files first.

Useful flags:
- `--dry-run` — preview detected hardware, chosen pack, and clients before touching anything.
- `--pack 3bpw` — override the auto-selected quant.
- `--port 8088` — change the local server port (default `8088`).
- `--clients claude,codex,pi` — explicitly choose which CLIs to wire up (`auto`, `all`, `none`).
- `--skip-build` / `--skip-pull` — skip already-completed steps when iterating.

Make sure `~/.local/bin` is on the user's `PATH` (e.g. `export PATH="$HOME/.local/bin:$PATH"` in `~/.zshrc`).

### Step 4 — Client Compatibility Notes (What `install.sh` Handles Automatically)

- **Sampling defaults:** Target optimal sampling for Qwen4-35B-A3B is `temperature=1.0, top_p=0.95, top_k=20, min_p=0.0, presence_penalty=0.0, repetition_penalty=1.0`. `qwen4-35b-server` sets `--temp 1.0 --top-p 0.95 --top-k 20` on the server so clients that omit sampling parameters inherit them automatically.
- **Native reasoning effort ladder (`qwen4_moe`):** Qwen4-35B-A3B natively supports **`off`**, **`low`**, **`high`** (default), and **`xhigh`** (sending `minimal` returns HTTP 400; `medium`/`max` fold). Pi's `thinkingLevelMap` maps `off -> "off"`, `low -> "low"`, `high -> "high"`, `xhigh -> "xhigh"`, and `null` for unsupported levels so Shift+Tab cycling stays exact.
- **Claude Code CLI (`claude-qwen4`):**
  - Uses Sushi's Anthropic `/v1/messages` endpoint (`ANTHROPIC_BASE_URL=http://127.0.0.1:8088`) without modifying `~/.claude/settings.json`.
  - Sets `CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK=1`, `CLAUDE_CODE_ATTRIBUTION_HEADER=0`, `CLAUDE_CODE_MAX_CONTEXT_TOKENS`, `CLAUDE_CODE_MAX_OUTPUT_TOKENS`, and extended stream timeouts so long local prefills never trigger watchdog retries.
  - Pass `--no-mcp` (`claude-qwen4 --no-mcp`) to skip heavy MCP tool schemas for much faster cold TTFT and zero Docker MCP dependencies.
- **Codex CLI (`codex-qwen4` and `codex -p qwen4-local`):**
  - Uses Sushi's OpenAI Responses `/v1/responses` endpoint (`wire_api = "responses"`, `web_search = "disabled"`, plus `codex-model-instructions.md`).
  - **`codex-qwen4`** (recommended) uses a dedicated lean `CODEX_HOME` (`~/.local/share/qwen4-35b-a3b/codex`) with ~7.7k base prompt tokens and zero MCP bloat.
  - **`codex -p qwen4-local`** uses Codex 0.174+'s per-profile file `~/.codex/qwen4-local.config.toml` (leaving `~/.codex/config.toml` untouched). If your main `~/.codex/config.toml` has colliding namespaced MCP tools (e.g., both `mcp__cua_repl` and `mcp__node_repl` declaring `js`), disable the overlapping MCP server inside `~/.codex/qwen4-local.config.toml`.
- **Pi CLI (`pi --provider qwen4-local --model qwen4-35b-a3b`):**
  - Registers provider `qwen4-local` (`http://127.0.0.1:8088/v1`, `openai-completions`), enables it in `enabledModels`, sets default thinking to `high` and context-scaled compaction overrides, and registers the verified `tokenizer.json` if `PI_TOKENIZER_SPEED_CONFIG` is configured.

### Step 5 — Verify End-to-End

Run the smoke test script:

```zsh
./scripts/qwen4/verify.sh
```

This starts `qwen4-35b-server` temporarily if not running, verifies `/health`, `/v1/models`, all 4 native reasoning efforts (`off`, `low`, `high`, `xhigh`), SSE streaming tool calls with usage, and executes a live 1-turn check against each installed CLI (`claude-qwen4`, `codex-qwen4`, `pi`), then cleanly stops the temporary server.

> **Important macOS QoS rule for setup agents:** Always stop any server started from an agent shell (`qwen4-35b-stop`) when verification finishes. Background/agent shells are reniced by macOS and clock the GPU lower — instruct the user to launch `qwen4-35b-server` directly from their own interactive terminal for full speed.

---

## Day-to-Day Usage

```zsh
# 1. Start the local server in a terminal (runs at full interactive QoS on port 8088)
qwen4-35b-server

# 2. Use it in your preferred CLI:
codex-qwen4                                           # Codex CLI (lean, fastest TTFT)
codex -p qwen4-local                                  # Codex CLI (your main ~/.codex MCPs/hooks)
claude-qwen4                                          # Claude Code CLI
claude-qwen4 --no-mcp                                 # Claude Code CLI (lean, skips MCP schemas)
pi --provider qwen4-local --model qwen4-35b-a3b       # Pi CLI (or pick via /model / Ctrl+P)

# 3. Stop the server cleanly when done
qwen4-35b-stop
```

### Memory & Performance Tips (Especially on 24–36 GB Macs)
- **Watch swap when running beside Docker or heavy browsers:** On a 36 GB Mac, `4bpw` wires ~20.6 GiB Metal + ~1.4 GiB host RSS. Heavy Docker stacks can push macOS into swap, slowing SSD prefix-cache restores and n-gram PLE lookups. Quitting unused Docker VMs or heavy browser tabs keeps inference completely swap-free.
- **Tighter RAM flags (override per launch):** Any `sushi serve` flag can be appended directly to `qwen4-35b-server`, e.g.:
  ```zsh
  qwen4-35b-server --no-vision --ctx-size 65536 --prefill-chunk-max 2048
  ```
- **What this fork optimizes over upstream Sushi:**
  - Multi-TG coalesced `top_k` sampler (`sushi_sampler_topk_s1`/`s2`) + 1-simdgroup `sushi_shortlist_draw` + Chunk A draft rerank.
  - 1-dispatch direct-indexed STQ top-32 rescoring (`sushi_exl3_rows_rescore`).
  - Zero-copy uniform 1-bank `rate_groups` routed MoE (`Ragged.initSingleBank`) + non-NAX `group = 2` expert deduplication on verify widths.
  - 30+ core non-NAX QSA decode attention split tuning (`nsplit = 32`), lifted counted-finish row cap (`3 -> 4`), pure-SIMD `decodeDense` + `steel_gemm_fused` prefill, and auto `chunk = 4096` selection on Qwen4 auto-context loads.
  - Coalesced `pwritev` + 4-thread parallel hashing for prefix-cache saves and 4-thread `preadv` + direct-to-`MTLBuffer` parallel prefix-cache restores.
  - Clamped `joined` / warmup rows by `max_concurrent` (reclaims ~225–286 MB pinned static GPU RAM).
