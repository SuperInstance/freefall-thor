#!/usr/bin/env bash
# Freefall-on-Thor proof sequence. Run on the Thor AFTER install.sh.
# Every step is harmless: fake backends first, then dry-run, then a
# Background task on a scratch editor, then Drive (consent) on the same
# scratch file. Evidence lands in ~/freefall-proof/.
set -u
FF="$HOME/freefall"
BIN="$FF/clients/target/release/freefall-linux"
TOK=$(sudo grep -o "FREEFALL_WRAPPER_TOKEN=.*" /etc/freefall-thor/wrapper.env | cut -d= -f2)
OUT="$HOME/freefall-proof"; mkdir -p "$OUT"
export DISPLAY=:1 XAUTHORITY=/run/user/1000/gdm/Xauthority

echo "== 0. brain + wrapper health =="
curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/health; echo
"$FF/.venv/bin/freefall" doctor --stt parakeet:v3 || true

echo "== 1. fake dry-run (no desktop touched) =="
"$BIN" --fake --brain ws://127.0.0.1:8765/v1/session --mode dry-run \
  --text "show me a dry run" --seconds 60 | tee "$OUT/01-fake-dryrun.txt"

echo "== 2. real dry-run on Thor desktop (plans, posts nothing) =="
"$BIN" --brain ws://127.0.0.1:8765/v1/session --mode dry-run \
  --text "open the text editor" --seconds 90 | tee "$OUT/02-real-dryrun.txt"

echo "== 3. background proof on scratch editor =="
printf '' > /tmp/freefall-proof.txt
(gnome-text-editor /tmp/freefall-proof.txt >/dev/null 2>&1 &)
sleep 3
curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/screenshot -o "$OUT/03-before.jpg"
"$BIN" --brain ws://127.0.0.1:8765/v1/session --mode background \
  --private gnome-text-editor --text "type hello in the text editor" \
  --seconds 180 | tee "$OUT/03-background.txt"
curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/screenshot -o "$OUT/03-after.jpg"

echo "== 4. drive proof via wrapper (consent in request) =="
curl -s -X POST -H "X-Freefall-Token: $TOK" -H "Content-Type: application/json" \
  -d '{"text":"type hello in the text editor","mode":"drive","drive_consent":true,"seconds":180}' \
  http://127.0.0.1:8220/api/task; echo
for i in $(seq 1 40); do
  S=$(curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/status)
  echo "$S" | head -c 200; echo
  echo "$S" | grep -q '"state": "done"\|"state": "failed"' && break
  sleep 5
done
curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/screenshot -o "$OUT/04-drive-after.jpg"
curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/transcript > "$OUT/04-drive-transcript.json"

echo "== 5. MCP smoke (tools list + observe) =="
MTOK=$(sudo grep -o "FREEFALL_MCP_TOKEN=.*" /etc/freefall-thor/mcp.env | cut -d= -f2)
curl -s -m 10 -X POST http://127.0.0.1:8766/mcp \
  -H "Authorization: Bearer $MTOK" -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | head -c 2000 | tee "$OUT/05-mcp-tools.txt"; echo

echo "== cleanup =="
pkill -f "[g]nome-text-editor" || true
rm -f /tmp/freefall-proof.txt
echo "PROOF-DONE evidence in $OUT"
