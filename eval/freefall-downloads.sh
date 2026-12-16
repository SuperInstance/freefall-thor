#!/usr/bin/env bash
# Freefall model downloads: serial smallest->largest, single-stream curl,
# quarantine -> sha256 gate -> admit + receipt. Max 3 attempts per file.
set -u
Q="$HOME/freefall-eval/quarantine"
LEDGER="$HOME/freefall-eval/waste-ledger.jsonl"
mkdir -p "$Q" "$HOME/.freefall/models/parakeet-tdt-0.6b-v3-int8" "$HOME/models/Qwen3-VL-30B-A3B-GGUF"
log() { echo "[$(date -u +%FT%TZ)] $*"; }
# name|url|bytes|sha256|destdir
ITEMS=(
"config.json|https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/36f28a2de19134f6ff12d6fe9da639041b92ae7f/config.json|131|7bca5613d27a6afbd685bc7fed04a216e75370c5e62db1d14dbd97bbdc8b29cd|$HOME/.freefall/models/parakeet-tdt-0.6b-v3-int8"
"vocab.txt|https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/36f28a2de19134f6ff12d6fe9da639041b92ae7f/vocab.txt|93939|d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d|$HOME/.freefall/models/parakeet-tdt-0.6b-v3-int8"
"decoder_joint-model.int8.onnx|https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/36f28a2de19134f6ff12d6fe9da639041b92ae7f/decoder_joint-model.int8.onnx|18202004|eea7483ee3d1a30375daedc8ed83e3960c91b098812127a0d99d1c8977667a70|$HOME/.freefall/models/parakeet-tdt-0.6b-v3-int8"
"encoder-model.int8.onnx|https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/36f28a2de19134f6ff12d6fe9da639041b92ae7f/encoder-model.int8.onnx|652183999|6139d2fa7e1b086097b277c7149725edbab89cc7c7ae64b23c741be4055aff09|$HOME/.freefall/models/parakeet-tdt-0.6b-v3-int8"
"mmproj-Qwen3VL-30B-A3B-Instruct-F16.gguf|https://huggingface.co/Qwen/Qwen3-VL-30B-A3B-Instruct-GGUF/resolve/main/mmproj-Qwen3VL-30B-A3B-Instruct-F16.gguf|1083499584|cae72cf123cc9e08d553cd5a5055d6d3cf0f82652aa41c3e4aa424cda9a26f7f|$HOME/models/Qwen3-VL-30B-A3B-GGUF"
"Qwen3VL-30B-A3B-Instruct-Q4_K_M.gguf|https://huggingface.co/Qwen/Qwen3-VL-30B-A3B-Instruct-GGUF/resolve/main/Qwen3VL-30B-A3B-Instruct-Q4_K_M.gguf|18556687168|87bb374d849f80ebdfabb304189fac9e0bd35a0f74506e6a59c51b206cbe863b|$HOME/models/Qwen3-VL-30B-A3B-GGUF"
)
fail=0
for item in "${ITEMS[@]}"; do
  IFS='|' read -r name url bytes sha dest <<< "$item"
  if [ -f "$dest/$name" ]; then
    got=$(sha256sum "$dest/$name" | cut -d' ' -f1)
    if [ "$got" = "$sha" ]; then log "SKIP $name already admitted, hash ok"; continue; fi
    log "EXISTING-BAD $name in dest with wrong hash; refetching to quarantine"
  fi
  part="$Q/$name.part"; done_ok=0
  for attempt in 1 2 3; do
    log "FETCH $name attempt $attempt (expect $bytes bytes)"
    curl -L --fail --limit-rate 6000k -C - --retry 3 --retry-delay 10 -o "$part" "$url" > "$Q/$name.curl.log" 2>&1
    rc=$?
    sz=$(stat -c%s "$part" 2>/dev/null || echo 0)
    echo "{\"ts\":\"$(date -u +%FT%TZ)\",\"file\":\"$name\",\"attempt\":$attempt,\"curl_rc\":$rc,\"bytes_kept\":$sz,\"bytes_expected\":$bytes}" >> "$LEDGER"
    log "FETCH $name curl_rc=$rc bytes=$sz"
    if [ "$rc" -ne 0 ] || [ "$sz" != "$bytes" ]; then log "INCOMPLETE $name (rc=$rc sz=$sz)"; sleep 5; continue; fi
    got=$(sha256sum "$part" | cut -d' ' -f1)
    log "HASH $name measured=$got expected=$sha"
    if [ "$got" = "$sha" ]; then
      mv "$part" "$dest/$name"
      printf '{"file":"%s","bytes":%s,"sha256":"%s","source":"%s","admitted":"%s"}\n' "$name" "$bytes" "$sha" "$url" "$(date -u +%FT%TZ)" > "$dest/$name.receipt.json"
      log "ADMITTED $name -> $dest/$name"; done_ok=1; break
    else
      log "HASH-FAIL $name; keeping quarantined part for resume, next attempt"
    fi
  done
  if [ "$done_ok" -ne 1 ]; then log "FAILED $name after 3 attempts"; fail=1; fi
done
if [ "$fail" -eq 0 ]; then log "FREEFALL-DOWNLOADS-DONE"; else log "FREEFALL-DOWNLOADS-INCOMPLETE"; fi
