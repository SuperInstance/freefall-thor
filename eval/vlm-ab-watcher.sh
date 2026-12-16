#!/usr/bin/env bash
# Waits for the Qwen3-VL GGUF download, starts the VLM service, runs the
# grounding A/B + planner sim v3. Logs to ~/thor-recovery-logs/freefall-vlm-ab.log
set -u
log() { echo "[$(date -u +%FT%TZ)] $*"; }
log "watcher start"
for i in $(seq 1 90); do
  if grep -q "FREEFALL-DOWNLOADS-DONE" ~/thor-recovery-logs/freefall-downloads.log; then break; fi
  if grep -q "FREEFALL-DOWNLOADS-INCOMPLETE" ~/thor-recovery-logs/freefall-downloads.log; then log "DOWNLOADS-INCOMPLETE; abort"; exit 1; fi
  sleep 60
done
grep -q "FREEFALL-DOWNLOADS-DONE" ~/thor-recovery-logs/freefall-downloads.log || { log "timeout waiting for downloads"; exit 1; }
log "downloads done; installing vlm unit"
sudo install -m 644 ~/freefall-thor/systemd/freefall-vlm.service /etc/systemd/system/freefall-vlm.service
sudo systemctl daemon-reload
sudo systemctl enable --now freefall-vlm.service
log "waiting for vlm health"
ok=0
for i in $(seq 1 40); do
  code=$(curl -s -o /dev/null -w "%{http_code}" -m 5 http://127.0.0.1:8002/v1/models 2>/dev/null || echo 000)
  log "health try $i http=$code"
  [ "$code" = "200" ] && { ok=1; break; }
  sleep 15
done
[ "$ok" = "1" ] || { log "VLM FAILED TO START"; sudo journalctl -u freefall-vlm --no-pager -n 30; exit 1; }
curl -s -m 5 http://127.0.0.1:8002/v1/models; echo
log "grounding A/B"
~/ml/.venv/bin/python ~/freefall-eval/grounding-ab-vlm.py
log "planner sim v3"
~/ml/.venv/bin/python ~/freefall-eval/planner-sim3.py
log "VLM-AB-DONE"
free -g | head -n 2
