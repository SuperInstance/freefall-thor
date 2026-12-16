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

# Editor setup shared by steps 3-4. GNOME Text Editor is single-instance
# and restores drafts: a fresh scratch file opens as a new tab in the
# existing window, possibly on another workspace, possibly behind the
# Activities overview or a leftover Run-a-Command dialog (both grab the
# keyboard). Proven sequence (2026-12-16): Escape out of overview/dialog,
# wait for the scratch window by title, move it to the current workspace,
# raise + X-focus it, enlarge it (planner/decider grounding needs a big
# target), clear the buffer, verify by screenshot.
setup_editor() {
  local scratch="$1" base wid cur i
  base=$(basename "$scratch")
  (gnome-text-editor "$scratch" >/dev/null 2>&1 &)
  for i in $(seq 1 30); do
    wid=$(xdotool search --name "$base" 2>/dev/null | tail -n 1)
    [ -n "$wid" ] && break; sleep 1
  done
  if [ -z "$wid" ]; then
    # Fallback: any Text Editor window whose title carries the scratch name.
    for cand in $(xdotool search --name "Text Editor" 2>/dev/null); do
      case "$(xdotool getwindowname "$cand" 2>/dev/null)" in
        *"$base"*) wid="$cand"; break ;;
      esac
    done
  fi
  [ -n "$wid" ] || { echo "editor window for $base never appeared" >&2; return 1; }
  echo "setup_editor: $base -> window $wid" >&2
  xdotool key Escape; sleep 0.5; xdotool key Escape; sleep 0.5
  cur=$(xdotool get_desktop)
  xdotool set_desktop_for_window "$wid" "$cur"; sleep 0.5
  xdotool windowraise "$wid"; xdotool windowfocus --sync "$wid"; sleep 0.5
  xdotool windowsize "$wid" 1700 950; xdotool windowmove "$wid" 110 80; sleep 0.5
  xdotool windowfocus --sync "$wid"; sleep 0.5
  xdotool key ctrl+a; sleep 0.3; xdotool key BackSpace; sleep 0.3
  echo "$wid"
}

echo "== 3. background proof on scratch editor =="
SCRATCH=$(mktemp /tmp/freefall-proof-XXXX.txt)
WID=$(setup_editor "$SCRATCH") || exit 1
EPID=$(xdotool getwindowpid "$WID"); echo "editor window $WID pid $EPID"
curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/screenshot -o "$OUT/03-before.jpg"
"$BIN" --brain ws://127.0.0.1:8765/v1/session --mode background \
  --private "pid:$EPID" --text "type hello in the text editor" \
  --seconds 180 | tee "$OUT/03-background.txt"
curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/screenshot -o "$OUT/03-after.jpg"

echo "== 4. drive proof via wrapper (consent in request) =="
setup_editor "$SCRATCH" >/dev/null || exit 1
curl -s -X POST -H "X-Freefall-Token: $TOK" -H "Content-Type: application/json" \
  -d '{"text":"type hello in the text editor","mode":"drive","drive_consent":true,"seconds":300}' \
  http://127.0.0.1:8220/api/task; echo
for i in $(seq 1 40); do
  S=$(curl -s -H "X-Freefall-Token: $TOK" http://127.0.0.1:8220/api/status)
  echo "$S" | head -c 200; echo
  echo "$S" | grep -q '"state": "done"\|"state": "failed"\|"state":"done"\|"state":"failed"' && break
  sleep 10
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
# Never pkill the editor: it is Casey's live session with restored drafts.
# The scratch buffer is unsaved; the on-disk scratch file stays empty.
rm -f "$SCRATCH"
echo "PROOF-DONE evidence in $OUT"
