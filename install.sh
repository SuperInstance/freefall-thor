#!/usr/bin/env bash
# Freefall-on-Thor install. Run ON the Thor as caseydigennaro, AFTER Casey
# approves running Freefall's code (execution-risk check, 2026-12-15).
# Idempotent-ish: safe to re-run; each step checks before acting.
set -euo pipefail
FF="$HOME/freefall"
FT="$HOME/freefall-thor"

echo "== 0. Thor patches (client + brain) =="
# drive-consent.patch: --drive-consent flag wired into session.create,
# KEEP_FRAMES 512 (frame mappings must outlive slow local-model turns),
# AT-SPI window-origin/role/focused fixes for GTK4 Background mode.
# brain-fixes.patch: decision_timeout_s (upstream hardcodes 8s for
# step_done/needs_replan decider calls; local 9B decider needs ~15-25s
# under load) + Background prompt note (type #N inserts directly).
cd "$FF"
for patch in drive-consent brain-fixes; do
  if git apply --check "$FT/patches/$patch.patch" 2>/dev/null; then
    git apply "$FT/patches/$patch.patch"; echo "$patch applied"
  elif git apply --reverse --check "$FT/patches/$patch.patch" 2>/dev/null; then
    echo "$patch already applied"
  else
    echo "PATCH CONFLICT ($patch) - inspect manually"; exit 1
  fi
done

echo "== 1. Python brain venv (Python 3.12, local-stt extra) =="
if [ ! -x "$FF/.venv/bin/freefall" ]; then
  python3 -m venv "$FF/.venv"
  "$FF/.venv/bin/pip" install -q --upgrade pip
  "$FF/.venv/bin/pip" install -q -e "$FF[local-stt]"
fi
"$FF/.venv/bin/freefall" --version

echo "== 2. Brain config =="
mkdir -p "$HOME/.config/freefall" "$HOME/freefall-runs"
# The brain refuses to start unless ~/.freefall is private (0700): its
# control socket lives there. A group-writable dir raises PermissionError
# with errno=None, which upstream cli.py misreports as "port already in
# use" (None matches its WSAEADDRINUSE=None sentinel) -> crash loop.
install -d -m 700 "$HOME/.freefall"
cp "$FT/config/config.toml" "$HOME/.config/freefall/config.toml"

echo "== 3. Speech model (pre-fetched + hash-verified; install is a no-op check) =="
"$FF/.venv/bin/freefall" speech-model status parakeet:v3 || "$FF/.venv/bin/freefall" speech-model install parakeet:v3

echo "== 4. Rust toolchain + Linux client (aarch64: build from source) =="
if ! command -v cargo >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
  # shellcheck disable=SC1091
  source "$HOME/.cargo/env"
fi
cd "$FF"
cargo build --release --locked --manifest-path clients/Cargo.toml -p freefall-linux
ls -lh clients/target/release/freefall-linux

echo "== 5. Tokens (generated locally, never committed) =="
sudo mkdir -p /etc/freefall-thor
if [ ! -f /etc/freefall-thor/mcp.env ]; then
  echo "FREEFALL_MCP_TOKEN=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')" | sudo tee /etc/freefall-thor/mcp.env >/dev/null
  sudo chmod 600 /etc/freefall-thor/mcp.env
fi
if [ ! -f /etc/freefall-thor/wrapper.env ]; then
  { echo "FREEFALL_WRAPPER_TOKEN=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    sudo grep "^FREEFALL_MCP_TOKEN=" /etc/freefall-thor/mcp.env; } | sudo tee /etc/freefall-thor/wrapper.env >/dev/null
  sudo chmod 600 /etc/freefall-thor/wrapper.env
fi

echo "== 5b. Wrapper venv =="
if [ ! -x "$FT/wrapper/.venv/bin/python" ]; then
  python3 -m venv "$FT/wrapper/.venv"
  "$FT/wrapper/.venv/bin/pip" install -q fastapi uvicorn httpx pillow numpy pydantic
fi

echo "== 6. systemd units =="
for u in freefall-brain freefall-vlm freefall-wrapper freefall-mcp; do
  sudo install -m 644 "$FT/systemd/$u.service" "/etc/systemd/system/$u.service"
done
sudo systemctl daemon-reload
sudo systemctl enable --now freefall-brain.service freefall-wrapper.service freefall-mcp.service
# VLM unit starts only once its GGUF files are admitted:
if [ -f "$HOME/models/Qwen3-VL-30B-A3B-GGUF/Qwen3VL-30B-A3B-Instruct-Q4_K_M.gguf" ]; then
  sudo systemctl enable --now freefall-vlm.service
else
  echo "VLM GGUF not admitted yet; freefall-vlm left disabled (planner stays qwen3.5:9b)"
fi

echo "== 7. Smoke checks =="
sleep 4
curl -s -m 5 http://127.0.0.1:8220/api/health || true; echo
"$FF/.venv/bin/freefall" doctor --stt parakeet:v3 || true
echo "INSTALL-DONE"
