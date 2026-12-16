"""Freefall Thor wrapper: LAN HTTP API in front of the Thor-desktop Freefall client.

The parent portal (phone/laptop web page) talks to this service. Each task
launches one `freefall-linux` client session against the Thor brain
(ws://127.0.0.1:8765/v1/session) on the Thor's own Xorg desktop. The client
captures/acts; this wrapper owns task lifecycle, the latest screenshot, the
transcript, and the stop button.

Safety posture:
- Modes: dry-run (default), guide, background, drive.
- Drive requires {"drive_consent": true} in the task request. The portal
  must ask Casey per task before sending it. The wrapper passes
  --drive-consent to the client only then.
- The headless client denies every brain confirmation (send/delete/pay/
  password), so risky steps stop the task safely instead of executing.
- One task at a time. POST /api/stop terminates the client; the client
  releases held keys/buttons on exit.
- Optional bearer token: set FREEFALL_WRAPPER_TOKEN in the unit env file.
  When set, every /api call needs header X-Freefall-Token: <token>.

Endpoints:
  GET  /api/health      brain/ollama/vlm reachability + current state
  POST /api/task        {text, mode?, private_app?, drive_consent?, seconds?}
  GET  /api/status      current/last task state + transcript tail
  GET  /api/transcript  full client stdout for the current/last task
  GET  /api/screenshot  latest desktop JPEG (1280 wide)
  POST /api/stop        stop the running task
  GET  /                tiny status page (portal embeds the API instead)
"""
from __future__ import annotations

import json
import os
import struct
import subprocess
import threading
import time
import urllib.request
import uuid
from pathlib import Path

import httpx
import numpy as np
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, StreamingResponse
from PIL import Image
from pydantic import BaseModel

CLIENT = os.environ.get("FREEFALL_CLIENT", "/home/caseydigennaro/freefall/clients/target/release/freefall-linux")
BRAIN = os.environ.get("FREEFALL_BRAIN", "ws://127.0.0.1:8765/v1/session")
DISPLAY = os.environ.get("FREEFALL_DISPLAY", ":1")
XAUTH = os.environ.get("FREEFALL_XAUTHORITY", "/run/user/1000/gdm/Xauthority")
TOKEN = os.environ.get("FREEFALL_WRAPPER_TOKEN", "")
MCP_TOKEN = os.environ.get("FREEFALL_MCP_TOKEN", "")
MCP_URL = os.environ.get("FREEFALL_MCP_URL", "http://127.0.0.1:8766/mcp")
STATE_DIR = Path(os.environ.get("FREEFALL_WRAPPER_STATE", "/home/caseydigennaro/freefall-thor-state"))
STATE_DIR.mkdir(parents=True, exist_ok=True)
SHOT = STATE_DIR / "latest.jpg"

app = FastAPI(title="Freefall Thor wrapper")
lock = threading.Lock()
task: dict = {"state": "idle"}


def check_token(x_freefall_token: str | None) -> None:
    if TOKEN and x_freefall_token != TOKEN:
        raise HTTPException(401, "bad or missing X-Freefall-Token")


def capture_jpeg() -> bool:
    """xwd root capture -> 1280-wide JPEG. Returns False on failure."""
    xwd = STATE_DIR / "cap.xwd"
    env = dict(os.environ, DISPLAY=DISPLAY, XAUTHORITY=XAUTH)
    try:
        subprocess.run(["xwd", "-root", "-silent", "-out", str(xwd)], env=env,
                       timeout=15, check=True, capture_output=True)
        d = xwd.read_bytes()
        hdr = struct.unpack(">25I", d[:100])
        (header_size, _v, _f, _depth, w, h, _x, _bo, _bu, _bbo, _bp, bpp, bpl,
         _vis, rmask, gmask, bmask, _brgb, _ce, ncolors, *_rest) = hdr
        off = header_size + ncolors * 12
        raw = np.frombuffer(d[off:off + bpl * h], dtype=np.uint8).reshape(h, bpl)
        px = raw[:, :w * (bpp // 8)].reshape(h, w, bpp // 8).astype(np.uint32)
        val = px[:, :, 0] | (px[:, :, 1] << 8) | (px[:, :, 2] << 16)
        if bpp == 32:
            val = val | (px[:, :, 3] << 24)

        def chan(mask: int) -> np.ndarray:
            shift = (mask & -mask).bit_length() - 1
            bits = bin(mask).count("1")
            return (((val & mask) >> shift) * 255 // ((1 << bits) - 1)).astype(np.uint8)

        im = Image.fromarray(np.dstack([chan(rmask), chan(gmask), chan(bmask)]))
        im.thumbnail((1280, 1280))
        im.save(SHOT, quality=70)
        return True
    except Exception:
        return False


def screenshot_loop(stop_evt: threading.Event) -> None:
    while not stop_evt.is_set():
        capture_jpeg()
        stop_evt.wait(2.0)


def run_task(tid: str, req: "TaskReq") -> None:
    cmd = [CLIENT, "--brain", BRAIN, "--text", req.text, "--mode", req.mode,
           "--seconds", str(req.seconds)]
    if req.private_app:
        cmd += ["--private", req.private_app]
    if req.mode == "drive":
        cmd += ["--drive-consent"]
    env = dict(os.environ, DISPLAY=DISPLAY, XAUTHORITY=XAUTH)
    log_path = STATE_DIR / f"task-{tid}.log"
    stop_evt = threading.Event()
    shot_thread = threading.Thread(target=screenshot_loop, args=(stop_evt,), daemon=True)
    shot_thread.start()
    t0 = time.time()
    with open(log_path, "w") as log:
        proc = subprocess.Popen(cmd, env=env, stdout=log, stderr=subprocess.STDOUT)
        with lock:
            task.update(proc=proc, pid=proc.pid)
        rc = proc.wait()
    stop_evt.set()
    capture_jpeg()
    text = log_path.read_text(errors="replace")
    with lock:
        task.update(state="done" if rc == 0 else "failed", exit_code=rc,
                    finished_at=time.time(), elapsed_s=round(time.time() - t0, 1),
                    blocked_on_confirmation=("confirm" in text.lower() and rc != 0))
        task.pop("proc", None)


class TaskReq(BaseModel):
    text: str
    mode: str = "dry-run"
    private_app: str | None = None
    drive_consent: bool = False
    seconds: int = 180


@app.get("/api/health")
def health(x_freefall_token: str | None = Header(default=None)):
    check_token(x_freefall_token)
    out = {"wrapper": "ok", "state": task.get("state")}
    for name, url in [("brain", "http://127.0.0.1:8765/"), ("ollama", "http://127.0.0.1:11434/api/tags"),
                      ("vlm", "http://127.0.0.1:8002/v1/models"), ("jev", "http://127.0.0.1:8077/cards")]:
        try:
            urllib.request.urlopen(url, timeout=3)
            out[name] = "up"
        except urllib.error.HTTPError:
            # The brain is a websocket server: a plain GET gets an HTTP
            # error response, which still proves it is listening.
            out[name] = "up"
        except Exception as e:
            out[name] = f"down ({type(e).__name__})"
    return out


@app.post("/api/task")
def submit(req: TaskReq, x_freefall_token: str | None = Header(default=None)):
    check_token(x_freefall_token)
    if req.mode not in ("dry-run", "guide", "background", "drive"):
        raise HTTPException(422, "mode must be dry-run|guide|background|drive")
    if req.mode == "drive" and not req.drive_consent:
        raise HTTPException(403, "drive mode needs drive_consent=true (ask the user first)")
    if not req.text.strip():
        raise HTTPException(422, "text is empty")
    with lock:
        if task.get("state") == "running":
            raise HTTPException(409, "a task is already running; stop it first")
        tid = uuid.uuid4().hex[:12]
        task.clear()
        task.update(state="running", task_id=tid, text=req.text, mode=req.mode,
                    private_app=req.private_app, started_at=time.time())
    threading.Thread(target=run_task, args=(tid, req), daemon=True).start()
    return {"task_id": tid, "state": "running", "mode": req.mode}


@app.get("/api/status")
def status(x_freefall_token: str | None = Header(default=None)):
    check_token(x_freefall_token)
    with lock:
        out = {k: v for k, v in task.items() if k != "proc"}
    tid = out.get("task_id")
    if tid:
        p = STATE_DIR / f"task-{tid}.log"
        if p.exists():
            out["transcript_tail"] = p.read_text(errors="replace")[-3000:]
    return out


@app.get("/api/transcript")
def transcript(x_freefall_token: str | None = Header(default=None)):
    check_token(x_freefall_token)
    tid = task.get("task_id")
    if not tid:
        return JSONResponse({"error": "no task yet"}, status_code=404)
    p = STATE_DIR / f"task-{tid}.log"
    return {"task_id": tid, "transcript": p.read_text(errors="replace") if p.exists() else ""}


@app.get("/api/screenshot")
def screenshot(x_freefall_token: str | None = Header(default=None)):
    check_token(x_freefall_token)
    if task.get("state") != "running":
        capture_jpeg()
    if not SHOT.exists():
        raise HTTPException(503, "screenshot unavailable")
    return FileResponse(SHOT, media_type="image/jpeg")


@app.post("/api/stop")
def stop(x_freefall_token: str | None = Header(default=None)):
    check_token(x_freefall_token)
    with lock:
        proc = task.get("proc")
        if task.get("state") != "running" or proc is None:
            return {"state": task.get("state"), "stopped": False}
        proc.terminate()
    return {"stopped": True}


@app.api_route("/mcp", methods=["GET", "POST", "DELETE"])
async def mcp_proxy(request: Request, x_freefall_token: str | None = Header(default=None)):
    """Token-gated proxy to the loopback-only Freefall MCP server, so LAN
    MCP clients (Claude Code/Codex/Cursor) can reach it via :8220/mcp."""
    check_token(x_freefall_token)
    if not MCP_TOKEN:
        raise HTTPException(503, "MCP token not configured on wrapper")
    headers = {"Authorization": f"Bearer {MCP_TOKEN}",
               "Content-Type": request.headers.get("content-type", "application/json"),
               "Accept": request.headers.get("accept", "application/json, text/event-stream")}
    for h in ("mcp-session-id", "mcp-protocol-version", "last-event-id"):
        if h in request.headers:
            headers[h] = request.headers[h]
    body = await request.body()
    client = httpx.AsyncClient(timeout=httpx.Timeout(120.0, read=3600.0))
    req = client.build_request(request.method, MCP_URL, headers=headers, content=body)
    try:
        resp = await client.send(req, stream=True)
    except httpx.HTTPError:
        await client.aclose()
        raise HTTPException(503, "MCP server unreachable (freefall-mcp not running yet)")
    out_headers = {k: v for k, v in resp.headers.items()
                   if k.lower() in ("content-type", "mcp-session-id", "cache-control")}
    return StreamingResponse(resp.aiter_raw(), status_code=resp.status_code,
                             headers=out_headers, background=resp.aclose)


@app.get("/", response_class=HTMLResponse)
def index():
    return """<!doctype html><title>Freefall on Thor</title>
<h1>Freefall on Thor</h1>
<p>Voice/screen computer-use agent. Brain, planner, decider and speech all run on this Thor.</p>
<ul>
<li>POST /api/task {"text": "...", "mode": "dry-run|guide|background|drive", "drive_consent": true}</li>
<li>GET /api/status &middot; GET /api/screenshot &middot; POST /api/stop &middot; GET /api/health</li>
</ul>
<p>Drive mode moves the real mouse/keyboard and needs per-task consent. Risky steps
(send, delete, pay, passwords) are denied by the client and stop the task safely.
Esc twice on the Thor desktop also stops everything.</p>"""
