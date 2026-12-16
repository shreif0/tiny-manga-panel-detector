#!/usr/bin/env python3
"""
Minimalist live panel-to-panel demo for tiny-manga-panel-detector.

Env vars:
  DAEMON_BIN  path to panel_daemon binary (default: ../daemon/build/panel_daemon_x86_64)
  MODEL_DIR   dir containing yolo26n_{320,416}_int8.ncnn.param & yolo26n_416_int8.ncnn.bin
  DEMO_HOST   bind address (default: 127.0.0.1, set 0.0.0.0 for HF Spaces / Docker)
  DEMO_PORT   bind port (default: 7860)
"""

import base64
import glob
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from PIL import Image

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(BASE_DIR)
SAMPLES_DIR = os.path.join(BASE_DIR, "samples")

sys.path.insert(0, os.path.join(REPO_ROOT, "reading_order"))
import xy_cut

DAEMON_BIN = os.environ.get(
    "DAEMON_BIN",
    os.path.join(REPO_ROOT, "daemon", "build", "panel_daemon_x86_64"),
)
MODEL_DIR = os.environ.get("MODEL_DIR", os.path.join(REPO_ROOT, "models"))
PARAM_416 = os.path.join(MODEL_DIR, "yolo26n_416_int8.ncnn.param")
PARAM_320 = os.path.join(MODEL_DIR, "yolo26n_320_int8.ncnn.param")
WEIGHTS_BIN = os.path.join(MODEL_DIR, "yolo26n_416_int8.ncnn.bin")


def discover_samples():
    found = []
    for ext in ("*.jpg", "*.jpeg", "*.png", "*.webp"):
        found.extend(glob.glob(os.path.join(SAMPLES_DIR, ext)))
    found = sorted(found)
    return [
        {"id": os.path.basename(p), "label": f"Page {i + 1}"}
        for i, p in enumerate(found)
    ]


_DAEMONS = {}
_LOCK = threading.Lock()


def _ping(port: int) -> bool:
    try:
        s = socket.create_connection(("127.0.0.1", port), timeout=0.3)
        s.sendall(b"PING\n")
        r = s.recv(32).strip()
        s.close()
        return r == b"PONG"
    except Exception:
        return False


def _read_proc_mem_mb(pid: int):
    rss_kb = hwm_kb = 0
    try:
        with open(f"/proc/{pid}/status", "r") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    rss_kb = int(line.split()[1])
                elif line.startswith("VmHWM:"):
                    hwm_kb = int(line.split()[1])
    except Exception:
        pass
    return round(rss_kb / 1024.0, 1), round(hwm_kb / 1024.0, 1)


def _ensure_daemon(imgsz: int):
    port = 17542 if imgsz == 320 else 17544
    info = _DAEMONS.get(imgsz)
    if info and info["proc"].poll() is None and _ping(port):
        return port, info["proc"].pid
    param = PARAM_320 if imgsz == 320 else PARAM_416
    proc = subprocess.Popen(
        [DAEMON_BIN, param, WEIGHTS_BIN, str(imgsz), str(port), "600"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    for _ in range(40):
        if _ping(port):
            _DAEMONS[imgsz] = {"port": port, "proc": proc}
            return port, proc.pid
        time.sleep(0.05)
    raise RuntimeError(f"panel_daemon failed to start ({DAEMON_BIN})")


def analyze_image(img_bytes: bytes, imgsz: int = 320) -> dict:
    imgsz = 320 if int(imgsz) == 320 else 416
    img = Image.open(io.BytesIO(img_bytes))
    img.load()
    orig_w, orig_h = img.size

    disp = img.convert("L")
    disp.thumbnail((1100, 1500), Image.LANCZOS)
    buf_disp = io.BytesIO()
    disp.save(buf_disp, format="JPEG", quality=86)
    img_b64 = "data:image/jpeg;base64," + base64.b64encode(buf_disp.getvalue()).decode("ascii")

    sc = min(imgsz / max(1, orig_w), imgsz / max(1, orig_h))
    nw, nh = max(1, int(round(orig_w * sc))), max(1, int(round(orig_h * sc)))
    g = img.convert("L").resize((nw, nh), Image.BILINEAR)

    with _LOCK:
        port, pid = _ensure_daemon(imgsz)
        fd, pgm = tempfile.mkstemp(prefix="tmpd_in_", suffix=".pgm")
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(f"P5\n{nw} {nh}\n255\n".encode())
                f.write(g.tobytes())
            t0 = time.perf_counter()
            s = socket.create_connection(("127.0.0.1", port), timeout=8.0)
            s.sendall(f"DETECT {pgm}\n".encode())
            data = b""
            while not data.endswith(b"\n"):
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
            s.close()
            infer_ms = (time.perf_counter() - t0) * 1000.0
            rss_mb, hwm_mb = _read_proc_mem_mb(pid)
        finally:
            try:
                os.remove(pgm)
            except OSError:
                pass

    raw = json.loads(data.decode())
    t_sort0 = time.perf_counter()
    ordered = xy_cut.sort_reading_order(raw) if len(raw) > 1 else raw
    sort_ms = (time.perf_counter() - t_sort0) * 1000.0

    expanded_cnt = 0
    for p in ordered:
        rx, ry = p.get("rx", p["x"]), p.get("ry", p["y"])
        rw, rh = p.get("rw", p["w"]), p.get("rh", p["h"])
        p["expanded"] = (
            abs(p["x"] - rx) > 1e-4 or abs(p["y"] - ry) > 1e-4
            or abs(p["w"] - rw) > 1e-4 or abs(p["h"] - rh) > 1e-4
        )
        if p["expanded"]:
            expanded_cnt += 1

    pw4_ref = (
        {"infer_ms": 605, "peak_ram_mb": 21.9, "idle_ram_mb": 8.7}
        if imgsz == 320
        else {"infer_ms": 1015, "peak_ram_mb": 32.0, "idle_ram_mb": 9.8}
    )

    return {
        "image": img_b64,
        "width": orig_w,
        "height": orig_h,
        "imgsz": imgsz,
        "panels": ordered,
        "expanded_count": expanded_cnt,
        "telemetry": {
            "host_infer_ms": round(infer_ms, 1),
            "sort_ms": round(sort_ms, 2),
            "host_rss_mb": rss_mb,
            "host_peak_mb": hwm_mb,
            "pw4_infer_ms": pw4_ref["infer_ms"],
            "pw4_peak_ram_mb": pw4_ref["peak_ram_mb"],
            "pw4_idle_ram_mb": pw4_ref["idle_ram_mb"],
            "binary_mb": 1.7,
            "weights_mb": 2.5,
            "kindle_budget_mb": 60.0,
        },
    }


HTML_TEMPLATE = r"""<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>tiny-manga-panel-detector</title>
<style>
  body {
    max-width: 1020px; margin: 24px auto; padding: 0 16px 40px;
    background: #fff; color: #111;
    font-family: Georgia, "Times New Roman", serif; line-height: 1.5;
  }
  a { color: #0000ee; cursor: pointer; }
  a.cur { font-weight: bold; color: #111; text-decoration: none; }
  h1 { margin: 0 0 4px; font-size: 26px; }
  .sub { color: #444; margin: 0 0 16px; font-size: 15px; }
  .mono { font-family: "Courier New", Courier, monospace; }
  .stats {
    display: flex; flex-wrap: wrap; gap: 24px;
    border-top: 1px solid #ccc; border-bottom: 1px solid #ccc;
    padding: 12px 0; margin-bottom: 16px; font-size: 13.5px;
  }
  .stat { flex: 1; min-width: 220px; }
  .stat-head { display: flex; justify-content: space-between; margin-bottom: 4px; }
  .bar { height: 10px; background: #eee; border: 1px solid #999; margin-bottom: 4px; }
  .bar-fill { height: 100%; background: #111; transition: width 0.25s; }
  .muted { color: #666; font-size: 12px; }
  .bar-controls {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center;
    gap: 10px; margin-bottom: 14px; font-size: 14px;
  }
  button {
    font-family: inherit; font-size: 13px; background: #f4f4f4; color: #111;
    border: 1px solid #888; padding: 4px 10px; cursor: pointer;
  }
  button:hover { background: #e8e8e8; }
  .grid { display: grid; grid-template-columns: 1.05fr 0.95fr; gap: 24px; align-items: start; }
  @media (max-width: 780px) { .grid { grid-template-columns: 1fr; } }
  .col-label { display: flex; justify-content: space-between; font-size: 13px; color: #555; margin-bottom: 6px; }
  canvas { display: block; width: 100%; height: auto; border: 1px solid #222; background: #000; }
  .kindle-wrap {
    position: relative; width: 100%; max-width: 430px; margin: 0 auto;
    aspect-ratio: 1072 / 1448; background: #000; border: 10px solid #1c1c1c; box-sizing: border-box;
  }
  .k-badge {
    position: absolute; top: 8px; right: 8px; background: #fff; color: #000;
    border: 1px solid #000; font-family: "Courier New", Courier, monospace;
    font-size: 12px; font-weight: bold; padding: 1px 6px;
  }
  .nav { display: flex; justify-content: center; gap: 8px; margin-top: 10px; }
  footer { margin-top: 28px; padding-top: 12px; border-top: 1px solid #ccc; font-size: 12.5px; color: #666; }
</style>
</head>
<body>
<h1>tiny-manga-panel-detector</h1>
<p class="sub">On-device neural manga panel detection for a 2018 Kindle Paperwhite 4 (1 GHz CPU, no Python, no cloud).</p>

<div class="stats">
  <div class="stat">
    <div class="stat-head"><b>RAM (Kindle PW4)</b><span class="mono" id="ramVal">-- / 60 MB</span></div>
    <div class="bar"><div class="bar-fill" id="ramBar" style="width:36%"></div></div>
    <div class="muted" id="ramNote">Live daemon: -- MB RSS &middot; PyTorch: ~380 MB</div>
  </div>
  <div class="stat">
    <div class="stat-head"><b>Speed (1-thread CPU)</b><span class="mono" id="latVal">-- ms</span></div>
    <div class="bar"><div class="bar-fill" id="latBar" style="width:24%"></div></div>
    <div class="muted" id="latNote">Kindle PW4: -- ms &middot; 0 ms flip via preloader</div>
  </div>
  <div class="stat">
    <div class="stat-head"><b>Disk Size</b><span class="mono">4.2 MB</span></div>
    <div class="bar"><div class="bar-fill" style="width:7%"></div></div>
    <div class="muted">1.7 MB C++ binary + 2.5 MB INT8 weights</div>
  </div>
</div>

<div class="bar-controls">
  <div>
    <span id="samplesWrap">Pages: <span id="samplesBar"></span> &middot; </span>
    <label style="cursor:pointer; color:#0000ee; text-decoration:underline;">
      upload manga page<input type="file" id="fileInput" accept="image/*" style="display:none">
    </label>
  </div>
  <div>
    <label style="cursor:pointer;"><input type="radio" name="sz" value="320" checked onchange="setImgsz(320)"> 320px</label>
    &nbsp;
    <label style="cursor:pointer;"><input type="radio" name="sz" value="416" onchange="setImgsz(416)"> 416px</label>
    &nbsp;&middot;&nbsp;
    <label style="cursor:pointer;"><input type="checkbox" id="chkBubble" checked onchange="toggleBubble()"> bubble rescue</label>
  </div>
</div>

<div class="grid">
  <div>
    <div class="col-label"><span>Detected panels &amp; RTL reading order (click any)</span><span class="mono" id="panelCount">--</span></div>
    <canvas id="pageCanvas"></canvas>
  </div>
  <div>
    <div class="col-label"><span>Live panel-to-panel view (Kindle 1072&times;1448)</span><span class="mono" id="playState">auto-playing</span></div>
    <div class="kindle-wrap">
      <canvas id="kindleCanvas" width="536" height="724" style="width:100%;height:100%;border:0;"></canvas>
      <div class="k-badge" id="kBadge">Full</div>
    </div>
    <div class="nav">
      <button onclick="manualStep(1)">&larr; Next (RTL)</button>
      <button onclick="toggleAuto()" id="btnAuto">Pause</button>
      <button onclick="manualSelect(0)">Full</button>
      <button onclick="manualStep(-1)">Prev &rarr;</button>
    </div>
  </div>
</div>

<footer>
  Quantized INT8 NCNN port of <a href="https://huggingface.co/leoxs22/manga-panel-detector-yolo26n" target="_blank">leoxs22/manga-panel-detector-yolo26n</a>
  (Manga109-s) + &lt;2 ms C++ speech-bubble border expansion + Recursive X-Y Cut reading order. AGPL-3.0.<br>
  Sample manga pages: <i>Give My Regards to Black Jack</i> / SHUHO SATO (ブラックジャックによろしく / 佐藤秀峰),
  free secondary-use release via <a href="https://densho810.com/free/" target="_blank">densho810.com/free</a>.
</footer>

<script>
const SAMPLES = __SAMPLES_JSON__;
let curSample = SAMPLES.length ? SAMPLES[0].id : null;
let curUploadBlob = null, curImgsz = 320, useBubbleSafe = true;
let state = null, loadedImg = null, activePanelIdx = 0;
let autoPlay = true, autoTimer = null, animFrom = null, animTo = null, animStart = 0, animDur = 420;
let currentViewRect = { x: 0, y: 0, w: 1, h: 1 }, rafId = null;

function renderSampleLinks() {
  if (!SAMPLES.length) { document.getElementById("samplesWrap").style.display = "none"; return; }
  const bar = document.getElementById("samplesBar");
  bar.innerHTML = "";
  SAMPLES.forEach((s, i) => {
    if (i > 0) bar.appendChild(document.createTextNode(" / "));
    const a = document.createElement("a");
    a.textContent = s.label;
    if (!curUploadBlob && curSample === s.id) a.className = "cur";
    a.onclick = () => { curUploadBlob = null; curSample = s.id; renderSampleLinks(); runAnalyze(); };
    bar.appendChild(a);
  });
}
function setImgsz(sz) { curImgsz = sz; if (curUploadBlob || curSample) runAnalyze(); }
function toggleBubble() {
  useBubbleSafe = document.getElementById("chkBubble").checked;
  if (state && loadedImg) { transitionTo(activePanelIdx, 220); drawFullPage(); }
}
function rectForIdx(idx) {
  if (!state || idx <= 0 || !state.panels[idx - 1]) return { x: 0, y: 0, w: 1, h: 1 };
  const p = state.panels[idx - 1];
  return (!useBubbleSafe && p.rx !== undefined)
    ? { x: p.rx, y: p.ry, w: p.rw, h: p.rh }
    : { x: p.x, y: p.y, w: p.w, h: p.h };
}
function transitionTo(idx, dur) {
  activePanelIdx = idx; animFrom = { ...currentViewRect }; animTo = rectForIdx(idx);
  animStart = performance.now(); animDur = dur || 420;
  drawFullPage();
  if (!rafId) rafId = requestAnimationFrame(tickAnim);
}
function tickAnim(now) {
  rafId = null;
  if (!loadedImg || !animFrom || !animTo) return;
  const t = Math.min(1, (now - animStart) / Math.max(1, animDur));
  const e = t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
  currentViewRect = {
    x: animFrom.x + (animTo.x - animFrom.x) * e, y: animFrom.y + (animTo.y - animFrom.y) * e,
    w: animFrom.w + (animTo.w - animFrom.w) * e, h: animFrom.h + (animTo.h - animFrom.h) * e,
  };
  drawKindleScreen(currentViewRect);
  if (t < 1) rafId = requestAnimationFrame(tickAnim);
}
function scheduleAuto() {
  clearTimeout(autoTimer);
  if (!autoPlay || !state) return;
  autoTimer = setTimeout(() => {
    if (!autoPlay || !state) return;
    transitionTo((activePanelIdx + 1) % (state.panels.length + 1), 450);
    scheduleAuto();
  }, activePanelIdx === 0 ? 1100 : 1850);
}
function setAuto(on) {
  autoPlay = on;
  document.getElementById("btnAuto").textContent = on ? "Pause" : "Auto-play";
  document.getElementById("playState").textContent = on ? "auto-playing" : "paused";
  if (on) scheduleAuto(); else clearTimeout(autoTimer);
}
function toggleAuto() { setAuto(!autoPlay); }
function manualStep(d) { if (!state) return; setAuto(false); transitionTo((activePanelIdx + d + state.panels.length + 1) % (state.panels.length + 1), 320); }
function manualSelect(i) { if (!state) return; setAuto(false); transitionTo(i, 320); }

async function runAnalyze() {
  clearTimeout(autoTimer);
  const resp = curUploadBlob
    ? await fetch("/api/analyze?imgsz=" + curImgsz, { method: "POST", body: curUploadBlob })
    : await fetch("/api/analyze?sample=" + encodeURIComponent(curSample) + "&imgsz=" + curImgsz);
  state = await resp.json();
  const t = state.telemetry;
  document.getElementById("ramVal").textContent = `${t.pw4_peak_ram_mb} / ${t.kindle_budget_mb} MB`;
  document.getElementById("ramBar").style.width = Math.min(100, (t.pw4_peak_ram_mb / t.kindle_budget_mb) * 100).toFixed(1) + "%";
  document.getElementById("ramNote").textContent = `Live daemon: ${t.host_rss_mb} MB RSS (${t.pw4_idle_ram_mb} MB idle on PW4) · PyTorch: ~380 MB`;
  document.getElementById("latVal").textContent = `${t.host_infer_ms} ms`;
  document.getElementById("latBar").style.width = Math.min(100, (t.pw4_infer_ms / 2500) * 100).toFixed(1) + "%";
  document.getElementById("latNote").textContent = `Kindle PW4: ${t.pw4_infer_ms} ms · X-Y sort: ${t.sort_ms} ms · 0 ms flip via preloader`;
  document.getElementById("panelCount").textContent = `${state.panels.length} panels (${state.expanded_count} bubbles rescued)`;
  loadedImg = new Image();
  loadedImg.onload = () => {
    activePanelIdx = 0; currentViewRect = { x: 0, y: 0, w: 1, h: 1 };
    drawFullPage(); drawKindleScreen(currentViewRect);
    if (autoPlay) scheduleAuto();
  };
  loadedImg.src = state.image;
}
function drawFullPage() {
  const c = document.getElementById("pageCanvas"), ctx = c.getContext("2d");
  c.width = loadedImg.naturalWidth; c.height = loadedImg.naturalHeight;
  ctx.drawImage(loadedImg, 0, 0);
  const W = c.width, H = c.height;
  state.panels.forEach((p, idx) => {
    const num = idx + 1, isSel = (num === activePanelIdx);
    if (useBubbleSafe && p.rx !== undefined && p.expanded) {
      ctx.strokeStyle = "rgba(200,0,0,0.7)"; ctx.lineWidth = Math.max(2, W * 0.003);
      ctx.setLineDash([7, 5]); ctx.strokeRect(p.rx * W, p.ry * H, p.rw * W, p.rh * H); ctx.setLineDash([]);
    }
    const r = rectForIdx(num);
    ctx.strokeStyle = isSel ? "#0000ee" : "#118822";
    ctx.lineWidth = isSel ? Math.max(6, W * 0.008) : Math.max(3, W * 0.004);
    ctx.strokeRect(r.x * W, r.y * H, r.w * W, r.h * H);
    if (isSel) { ctx.fillStyle = "rgba(0,0,238,0.12)"; ctx.fillRect(r.x * W, r.y * H, r.w * W, r.h * H); }
    const cx = (r.x + r.w / 2) * W, cy = (r.y + r.h / 2) * H, sz = Math.max(30, W * 0.048);
    ctx.fillStyle = isSel ? "#0000ee" : "#111"; ctx.fillRect(cx - sz / 2, cy - sz / 2, sz, sz);
    ctx.fillStyle = "#fff"; ctx.font = `bold ${Math.round(sz * 0.62)}px "Courier New", monospace`;
    ctx.textAlign = "center"; ctx.textBaseline = "middle"; ctx.fillText(String(num), cx, cy + 1);
  });
}
function drawKindleScreen(r) {
  const c = document.getElementById("kindleCanvas"), ctx = c.getContext("2d");
  const CW = c.width, CH = c.height;
  ctx.fillStyle = "#000"; ctx.fillRect(0, 0, CW, CH);
  const sx = r.x * loadedImg.naturalWidth, sy = r.y * loadedImg.naturalHeight;
  const sw = Math.max(1, r.w * loadedImg.naturalWidth), sh = Math.max(1, r.h * loadedImg.naturalHeight);
  const sc = Math.min(CW / sw, CH / sh), dw = sw * sc, dh = sh * sc;
  ctx.drawImage(loadedImg, sx, sy, sw, sh, (CW - dw) / 2, (CH - dh) / 2, dw, dh);
  document.getElementById("kBadge").textContent = activePanelIdx > 0 ? `${activePanelIdx}/${state.panels.length}` : "Full";
}
document.getElementById("pageCanvas").addEventListener("click", e => {
  if (!state || !loadedImg) return;
  const rect = e.target.getBoundingClientRect();
  const nx = (e.clientX - rect.left) / rect.width, ny = (e.clientY - rect.top) / rect.height;
  for (let i = 0; i < state.panels.length; i++) {
    const r = rectForIdx(i + 1);
    if (nx >= r.x && nx <= r.x + r.w && ny >= r.y && ny <= r.y + r.h) { manualSelect(i + 1); return; }
  }
});
document.getElementById("fileInput").addEventListener("change", e => {
  const f = e.target.files[0]; if (!f) return;
  curUploadBlob = f; renderSampleLinks(); runAnalyze();
});
renderSampleLinks();
if (curSample) runAnalyze();
</script>
</body>
</html>
"""


class DemoHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, code: int, ctype: str, data: bytes):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        if parsed.path == "/":
            page = HTML_TEMPLATE.replace("__SAMPLES_JSON__", json.dumps(discover_samples()))
            self._send(200, "text/html; charset=utf-8", page.encode("utf-8"))
        elif parsed.path == "/api/analyze":
            sample = os.path.basename(qs.get("sample", [""])[0])
            imgsz = int(qs.get("imgsz", ["320"])[0])
            fpath = os.path.join(SAMPLES_DIR, sample)
            if not sample or not os.path.isfile(fpath):
                self._send(404, "application/json", b'{"error":"sample not found"}')
                return
            with open(fpath, "rb") as f:
                res = analyze_image(f.read(), imgsz=imgsz)
            self._send(200, "application/json", json.dumps(res).encode("utf-8"))
        else:
            self._send(404, "text/plain", b"Not found")

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        if parsed.path == "/api/analyze":
            imgsz = int(qs.get("imgsz", ["320"])[0])
            n = int(self.headers.get("Content-Length") or 0)
            res = analyze_image(self.rfile.read(n), imgsz=imgsz)
            self._send(200, "application/json", json.dumps(res).encode("utf-8"))
        else:
            self._send(404, "text/plain", b"Not found")


if __name__ == "__main__":
    host = os.environ.get("DEMO_HOST", "127.0.0.1")
    port = int(os.environ.get("DEMO_PORT", "7860"))
    srv = ThreadingHTTPServer((host, port), DemoHandler)
    print(f"tiny-manga-panel-detector demo at http://{host}:{port}", flush=True)
    srv.serve_forever()
