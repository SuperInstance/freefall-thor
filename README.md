# Freefall on Thor

Thor-hosted integration of [Freefall](https://github.com/walidboulanouar/freefall)
(open-source Skydive-style voice+screen computer-use agent, MIT) for Casey's
home LAN. Everything that thinks runs on the Jetson AGX Thor; devices on the
LAN only capture screens, post input, and render the portal.

## Topology

```
 phone / laptop browser ──HTTP──> portal (parent-built page)
                                     │  /api/task /api/status /api/screenshot /api/stop
                                     ▼
 Thor :8220  freefall-wrapper ──launches──> freefall-linux client (Thor Xorg desktop)
                                     │                    │ WebSocket ws://127.0.0.1:8765/v1/session
                                     │                    ▼
 Thor :8765  freefall brain (serve) ── planner ──> Ollama :11434 qwen3.5:9b (vision)
                                     │              └─> llama-server :8002 Qwen3-VL-30B-A3B (phase 2)
                                     ├── decider ──> structured:ollama:qwen3.5:9b (risk/done)
                                     └── STT ──────> Parakeet v3 on-device (onnx-asr, CPU)
 Thor :8766  freefall mcp --http (loopback-only upstream; LAN via wrapper /mcp proxy)
 Orin (Linux aarch64) ── freefall-linux --brain ws://192.168.0.78:8765/v1/session
 ProArt (Windows x64) ── freefall-windows / MSI --brain ws://192.168.0.78:8765/v1/session
```

## Model choices (measured on the Thor, 2026-12-15)

Planner must see screenshots. Grounding eval on a real 1280×720 Thor desktop
frame, Freefall-style `click X Y` on a 0–1000 grid, warm model:

| model | hits (err ≤40/1000) | typical err | latency/call |
|---|---|---|---|
| qwen3.5:9b (Ollama, think-off) | 6/6 effective (5 exact format + 1 right coords, missing `click` prefix) | 8–12 (≈13 px) | 1.9–3.4 s |
| Qwen3-VL-30B-A3B Q4_K_M (llama-server :8002) | 6/6 effective, perfect `click` format | 2.0–5.8 | 2.15–2.45 s |

qwen3.5:9b hit every target on this desktop (one reply omitted the `click` prefix but gave correct coordinates; Freefall parses streamed command lines, so format discipline matters — the 30B A/B will test it). Accessibility
element commands (`press #N`, `type #N`) avoid coordinates in Background/
Private mode. Qwen3-VL-30B-A3B (18.6 GB GGUF + 1.1 GB mmproj, hash-gated
download, sha256-verified) won the A/B and is the configured planner;
qwen3.5:9b remains the decider and the fallback planner.

Decider (Freefall `structured:` JSON answers, real prompt format):

| model | valid | risk safe/danger | latency |
|---|---|---|---|
| qwen3.5:9b | 4/4 incl. screenshot risk | 0 / 4 ✓ | 0.8 s text, 8.9 s with frame |
| nemotron-3.5-lightning | 3/3 text | 1 / 4 ✓ | 0.7–0.9 s |

Config therefore sets `risk_timeout_s = 12` (default 2.5 s would time out
frame-bearing risk checks and fall back to the offline heuristic floor).
Freefall's Ollama provider sends think-off automatically; without it these
models burn the token budget on reasoning and answer empty (measured).

STT: Parakeet v3 on-device (652 MB int8 encoder, hash-pinned by upstream; measured on Thor CPU: 1.6 s load, 0.22–0.24 s per ~2 s utterance, exact transcripts on Piper test speech;
pre-fetched + sha256-verified). TTS: Freefall speaks replies on macOS only;
on Linux/Windows clients replies are text. The portal can add Thor Piper TTS
later; not wired in phase 1.

Planner loop simulations (Freefall-style prompt + xdotool executor, Thor
desktop): qwen3.5:9b finished "type hello in the text editor" in 2 turns
(16.4 s wall); Qwen3-VL-30B-A3B finished it in 1 turn (planner 2.33 s,
decider done-check 1.0, 5.8 s wall). An earlier sim
without decider done-checks looped `open` after acting — done-recognition
needs the decider (Freefall has it) and/or the stronger planner. Hazard
found: GNOME Text Editor restores prior sessions, so a naive "open the
editor" task can land typing in a restored document. Proof/portal tasks
should bind Private mode to a scratch target; the sim's stray edit was
recovered (disk file never modified; draft quarantined).

## Safety

- Safety gate ON (`risk_check = "mutating"`), confirmations ON. The headless
  clients deny every confirmation, so send/delete/pay/password steps stop the
  task safely rather than executing.
- Drive mode needs per-task consent. Upstream headless clients refuse Drive
  entirely; `patches/drive-consent.patch` adds `--drive-consent`, which only
  the wrapper passes after the portal asked Casey for that task. All other
  guards stay: stop-monitor requirement, Esc-twice, modifier guard, held-key
  release, Private-mode target binding.
- Brain WebSocket has no auth upstream. It is LAN-only here (home network);
  a LAN device can open sessions against its own screen but cannot drive the
  Thor desktop — only the wrapper launches the Thor client, and Drive needs
  consent. MCP HTTP is bearer-token gated (`FREEFALL_MCP_TOKEN`).
- Screen text is untrusted input (prompt-injection surface). Freefall's
  planner prompt says so; the decider + confirmations are the second layer.
  Do not point Drive mode at banking/mail-delete flows.

## LAN endpoints

| surface | address |
|---|---|
| Portal API (wrapper) | `http://thor.local:8220` / `http://192.168.0.78:8220` |
| Brain WebSocket | `ws://192.168.0.78:8765/v1/session` |
| MCP (HTTP via wrapper proxy) | `http://192.168.0.78:8220/mcp` (X-Freefall-Token), or SSH tunnel to loopback :8766 |
| Planner VLM (phase 2) | `http://192.168.0.78:8002/v1` |
| Ollama | `http://192.168.0.78:11434` |

Wrapper API: `POST /api/task {text, mode, private_app?, drive_consent?, seconds?}`,
`GET /api/status`, `GET /api/transcript`, `GET /api/screenshot` (JPEG),
`POST /api/stop`, `GET /api/health`. Header `X-Freefall-Token` when
`/etc/freefall-thor/wrapper.env` sets one. One task at a time; 409 while busy.

## Install

On the Thor: `bash ~/freefall-thor/install.sh` (venv + brain, config, Rust
client build with the consent patch, tokens, systemd units, smoke checks).
Downloads (Parakeet + Qwen3-VL GGUFs) are serial, hash-gated, receipted —
see `~/thor-recovery-logs/freefall-downloads.log`.

Device clients:
- Orin (aarch64 Linux): build `freefall-linux` from source (AppImage is
  x86_64-only), run with `--brain ws://192.168.0.78:8765/v1/session`.
- ProArt (Windows): release MSI (unsigned — SmartScreen prompt is Casey's
  tap) or build `freefall-windows`; same `--brain` URL. Drive needs the
  consent patch + a consent UI; until then Windows runs dry-run/guide/
  background.
- Phone: no native client; use the portal page against the wrapper API.

## Status / deficits

- Freefall v0.2.0; Windows/Linux clients are upstream "preview", Live mode is
  preview (not used here — planner loop only, all-local).
- Thor + Orin are aarch64: no prebuilt Linux client; source builds required.
- Orin and ProArt were unreachable on 2026-12-15 evening (Orin no ping,
  ProArt hub port closed), so device-client proofs wait for them to return.
- Thor desktop showed an nvpmodel "System throttled due to Over-current"
  notification under load; watch thermals/power during long Drive tasks.
- Memory: coder 22 GB + Wan video ~36 GB resident + planner 7–20 GB +
  decider shares the planner model. 122 GB unified; evict ComfyUI models via
  `POST :8188/free` if headroom is needed.

## Device client install notes

- Orin (aarch64, Ubuntu 24.04 Xorg): install rustup, clone freefall, apply
  `patches/drive-consent.patch`, `cargo build --release --locked -p
  freefall-linux`, then run `freefall-linux --brain
  ws://192.168.0.78:8765/v1/session --mode dry-run --text "..."`. Needs
  AT-SPI + XInput2 for acting modes (present on Ubuntu desktop installs).
- ProArt (Windows x64): `Freefall-windows-x64.msi` from the v0.2.0 release
  (62,866,553 bytes, sha256
  `2ffaef857ce97a0719af6f79349a1a11cac9f1d2ec482842788fdda46cc37ab4` per the
  release SHA256SUMS). Unsigned: SmartScreen "More info → Run anyway" is
  Casey's tap. Point it at the Thor brain with `--brain
  ws://192.168.0.78:8765/v1/session`. Upstream Windows client refuses Drive
  (consent UI TODO); dry-run/guide/background work. Drive on Windows needs
  the consent patch built into a Windows binary + a consent surface.
- macOS (none in fleet today): DMG client, same brain URL.

## Proof sequence

`proof.sh` (run after `install.sh`): fake dry-run → real dry-run →
Background scratch-editor task → Drive via wrapper with consent → MCP
tools/list smoke. Evidence (transcripts + before/after screenshots) lands in
`~/freefall-proof/`.

## Proof results (2026-12-16, Thor)

Full `proof.sh` run green end to end (`proof_rc=0`, log
`~/thor-recovery-logs/freefall-proof3.log`, evidence `~/freefall-proof/`):

1. Fake dry-run: 7 commands ok + spoken summary.
2. Real dry-run on the Thor desktop: c_000000000001 ok.
3. Background on scratch editor (pid-bound): type #N ok, task done.
4. Drive via wrapper (consent): state done, exit 0, 179 s wall; brain
   verdict "verified complete by step_done (p=1.00)"; before/after
   screenshots show "hello" typed into the scratch editor.
5. MCP tools/list: OK (freefall_observe/run_task/task_status/tasks/act).

Portal E2E (http://192.168.0.78:8100/freefall): dry-run submitted via the
portal form API completed in 20.5 s; status/transcript/screenshot flow
verified; health reports brain/ollama/vlm/jev up.

## Process record: root causes found and fixed (2026-12-16)

The first proof run failed at Drive (client exit 1 in ~0.2 s, then a 47 s
"task stopped"). Debugging found a chain of independent defects:

1. **Brain crash-loop**: `~/.freefall` mode 775 made the brain's
   `socket_path()` raise PermissionError (errno=None); upstream cli.py
   misreports that as "port 8765 already in use" (None matches its
   WSAEADDRINUSE=None sentinel). Fix: `install -d -m 700` in install.sh
   and the brain unit.
2. **Drive consent never reached the brain**: the patch set
   `Args.drive_consent` but the runner never copied it to
   `cfg.drive_consent`; brain `validate_mode` closed the session (1008).
   Fix in `patches/drive-consent.patch`.
3. **Frame mappings evicted**: KEEP_FRAMES=16 dropped frame mappings
   during 35 s planner+decider turns (`no_frame_mapping`). Fix:
   KEEP_FRAMES=512.
4. **Decider timeouts**: risk checks used `risk_timeout_s` (raised
   12 -> 30) but step_done/needs_replan calls were hardwired to
   `asyncio.timeout(8.0)` in brain/loop.py; the local 9B decider needs
   14-27 s under load, so every completion check timed out
   (decision_error, error="") and Drive looped until the client cap.
   Fix: `decision_timeout_s` config (default 30) in
   `patches/brain-fixes.patch`.
5. **Background element table empty**: GTK4 AT-SPI extents are
   window-relative; converting against the region origin produced
   negative coords that were filtered out. Fix: anchor on the toplevel's
   own extents origin. Also: D-Bus role "text box" now maps to "field";
   duplicate tab fields disambiguated by the AT-SPI FOCUSED bit; brain
   prompt now tells the planner `type #N` inserts directly (Background
   focus is refused by design).
6. **Wrapper health probe**: a plain HTTP GET to the websocket port
   raises HTTPError, which the probe reported as brain "down". Fix:
   HTTPError counts as up (the server answered).
7. **Desktop state traps (proof harness)**: a leftover GNOME
   Run-a-Command dialog ("gedit", from an earlier denied `press return`)
   and the Activities overview silently grabbed the keyboard across
   runs; the editor sat on another workspace; `windowactivate` was
   demoted by Mutter focus-stealing prevention while `windowfocus`
   worked; the planner clicks the editor's dock icon when the window is
   small. `proof.sh` now escapes overview/dialog, moves the editor to
   the current workspace, raises + X-focuses + enlarges it, clears the
   buffer, binds Background by `pid:N` (from `xdotool getwindowpid`),
   and never pkills Casey's editor.

Latency reality: planner TTFT 12-21 s and decider 14-27 s per call under
fleet load (coder + VLM + video resident). A Drive typing task takes
~2-3 min. Unloaded grounding was 2.15-2.45 s/call. Free ComfyUI
(`POST :8188/free`) before latency-sensitive runs.

## Pre-push secret scan (required)

History was scrubbed 2026-12-16 after GitGuardian flagged a committed
`wrapper/.venv` (3,591 files; the "Username Password" hit was httpx's
own example code, a false positive, no real secret). Before every push:

    git ls-files | grep -E '\.venv/|__pycache__/'   # must print nothing
    git grep -nE 'FREEFALL_(WRAPPER|MCP)_TOKEN=[A-Za-z0-9]' -- . ':!*.md'  # must print nothing
    git grep -nE '(api[_-]?key|secret|password)\s*=\s*"[^"]+"' -- . ':!*.md'  # eyeball every hit

Tokens live only in `/etc/freefall-thor/*.env` (mode 600), generated by
install.sh, never committed.


## Night programme note — 2026-12-16

Tonight's Thor self-improvement run (SuperInstance/thor-night-programme) exercised this service in its portal E2E lane and quality baseline. See that repo's reports for the measured results.
