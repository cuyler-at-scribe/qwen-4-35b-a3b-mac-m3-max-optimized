#!/usr/bin/env zsh
# End-to-end smoke test for the local Sushi Qwen4-35B-A3B server and configured CLIs
# (OpenAI /v1/chat/completions, Claude Code CLI, Codex CLI, and Pi CLI).
set -euo pipefail

INSTALL_JSON="$HOME/.local/share/qwen4-35b-a3b/installation.json"
[[ -f "$INSTALL_JSON" ]] || { print -u2 "Missing $INSTALL_JSON — run scripts/qwen4/install.sh first."; exit 1; }

PORT="${QWEN4_PORT:-$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["server"]["port"])' "$INSTALL_JSON")}"
STARTED_HERE=0
LOG_FILE="$(mktemp -t qwen4-verify.XXXXXX.log)"

cleanup() {
  if (( STARTED_HERE )); then
    "$HOME/.local/bin/qwen4-35b-stop" >/dev/null 2>&1 || true
  fi
  rm -f "$LOG_FILE"
}
trap cleanup EXIT

if ! curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
  print -r -- "[verify] Starting qwen4-35b-server on port ${PORT}..."
  "$HOME/.local/bin/qwen4-35b-server" >"$LOG_FILE" 2>&1 &
  STARTED_HERE=1
  for _ in {1..240}; do
    if curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
      break
    fi
    sleep 0.25
  done
  curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 || {
    print -u2 "[verify] Server failed to become healthy; log tail:"
    tail -n 40 "$LOG_FILE" >&2
    exit 1
  }
fi

print -r -- "[verify] Checking /v1/models and native reasoning efforts (off/low/high/xhigh) + SSE tool calls..."
python3 - "$PORT" <<'PY'
import json, sys, urllib.request

port = int(sys.argv[1])
base = f"http://127.0.0.1:{port}"

with urllib.request.urlopen(f"{base}/v1/models", timeout=10) as r:
    models = json.loads(r.read())
assert models.get("data"), "Empty /v1/models response"
m0 = models["data"][0]
print(f"  model={m0['id']} ctx={m0.get('context_length')} efforts={m0.get('reasoning_efforts')}")

def post_chat(payload):
    req = urllib.request.Request(
        f"{base}/v1/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "Authorization": "Bearer local"},
    )
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.status, r.headers.get("X-Sushi-Effort-Notice"), r.read().decode()

for eff in ("off", "low", "high", "xhigh"):
    st, notice, raw = post_chat({
        "model": "qwen4-35b-a3b",
        "messages": [{"role": "user", "content": "Reply with just 42."}],
        "max_tokens": 64,
        "reasoning_effort": eff,
        "temperature": 1.0, "top_p": 0.95, "top_k": 20,
    })
    d = json.loads(raw)
    rc = d["choices"][0]["message"].get("reasoning_content")
    assert st == 200 and notice is None, f"eff={eff} st={st} notice={notice}"
    if eff == "off":
        assert not rc, f"effort=off produced reasoning_content: {rc!r}"
    print(f"  effort={eff}: OK (reasoning={bool(rc)})")

st, _, raw = post_chat({
    "model": "qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "Call ping with value 'ok'."}],
    "tools": [{
        "type": "function",
        "function": {
            "name": "ping",
            "description": "Echo a value",
            "parameters": {"type": "object", "properties": {"value": {"type": "string"}}, "required": ["value"]},
        },
    }],
    "max_tokens": 256,
    "reasoning_effort": "low",
    "stream": True,
    "stream_options": {"include_usage": True},
})
assert st == 200
saw_tool = any('"tool_calls"' in ln for ln in raw.splitlines())
saw_usage = any('"usage"' in ln for ln in raw.splitlines())
assert saw_tool and saw_usage, f"SSE check failed: tool={saw_tool} usage={saw_usage}"
print("  SSE streaming + tools + usage: OK")
PY

if [[ -x "$HOME/.local/bin/claude-qwen4" ]] && command -v claude >/dev/null 2>&1; then
  print -r -- "[verify] Testing Claude Code CLI (claude-qwen4 --no-mcp)..."
  OUT="$("$HOME/.local/bin/claude-qwen4" --no-mcp --effort low --permission-mode bypassPermissions -p "Reply with ONLY the word CLAUDEOK.")"
  print -r -- "  claude-qwen4: OK ($OUT)"
fi

if [[ -x "$HOME/.local/bin/codex-qwen4" ]] && command -v codex >/dev/null 2>&1; then
  print -r -- "[verify] Testing Codex CLI (codex-qwen4 exec)..."
  OUT="$("$HOME/.local/bin/codex-qwen4" exec -c 'model_reasoning_effort="low"' --skip-git-repo-check --sandbox read-only "Reply with ONLY the word CODEXOK." 2>/dev/null | tail -n 1)"
  print -r -- "  codex-qwen4: OK ($OUT)"
fi

if command -v pi >/dev/null 2>&1 && pi --list-models 2>/dev/null | grep -q 'qwen4-35b-a3b'; then
  print -r -- "[verify] Testing Pi CLI (qwen4-local/qwen4-35b-a3b)..."
  OUT="$(pi --provider qwen4-local --model qwen4-35b-a3b --thinking off --no-session -p "Reply with ONLY the word PIOK.")"
  print -r -- "  pi: OK ($OUT)"
fi

print -r -- "[verify] All checks passed!"
