"""Neural YOLO26n + Bubble-Safe Panel Detector & Recursive X-Y Cut Sorter (for Scribe KF8 Panel View)."""

import json
import os
import socket
import subprocess
import tempfile
import threading
import time
from typing import List, Optional

from PIL import Image

_REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DAEMON_BIN = os.environ.get("DAEMON_BIN", os.path.join(_REPO_ROOT, "daemon", "build", "panel_daemon_x86_64"))
MODEL_DIR = os.environ.get("MODEL_DIR", os.path.join(_REPO_ROOT, "models"))
MODEL_PARAM = os.environ.get("MODEL_PARAM", os.path.join(MODEL_DIR, "yolo26n_416_int8.ncnn.param"))
MODEL_BIN = os.environ.get("MODEL_BIN", os.path.join(MODEL_DIR, "yolo26n_416_int8.ncnn.bin"))
DAEMON_PORT = int(os.environ.get("DAEMON_PORT", "17512"))

_LOCK = threading.Lock()
_PROC: Optional[subprocess.Popen] = None


def is_available() -> bool:
    return os.path.isfile(DAEMON_BIN) and os.path.isfile(MODEL_PARAM) and os.path.isfile(MODEL_BIN)


def _ping() -> bool:
    try:
        s = socket.create_connection(("127.0.0.1", DAEMON_PORT), timeout=0.35)
        s.sendall(b"PING\n")
        resp = s.recv(32).strip()
        s.close()
        return resp == b"PONG"
    except Exception:
        return False


def _ensure_daemon() -> bool:
    global _PROC
    if not is_available():
        return False
    if _ping():
        return True
    _PROC = subprocess.Popen(
        [DAEMON_BIN, MODEL_PARAM, MODEL_BIN, "416", str(DAEMON_PORT), "300"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    for _ in range(40):
        if _ping():
            return True
        time.sleep(0.05)
    return False


# ── Exact Python port of our 22/22 verified Recursive X-Y Cut Sorter ──────────

def sort_reading_order(panels: List[dict]) -> List[dict]:
    if len(panels) <= 1:
        return panels

    def sx(p): return p.get("rx", p["x"])
    def sy(p): return p.get("ry", p["y"])
    def sw(p): return p.get("rw", p["w"])
    def sh(p): return p.get("rh", p["h"])

    def group_bounds(grp):
        min_x = min(sx(p) for p in grp)
        min_y = min(sy(p) for p in grp)
        max_x = max(sx(p) + sw(p) for p in grp)
        max_y = max(sy(p) + sh(p) for p in grp)
        return min_x, min_y, max_x, max_y

    def find_h_cut(grp, tol):
        items = sorted(
            ((sy(p) + max(1e-6, sh(p)) * tol, sy(p) + max(1e-6, sh(p)) * (1.0 - tol), p) for p in grp),
            key=lambda t: (t[0], t[1]),
        )
        best_i, best_gap = None, -1e9
        max_b = items[0][1]
        for i in range(len(items) - 1):
            if items[i][1] > max_b:
                max_b = items[i][1]
            gap = items[i + 1][0] - max_b
            if gap >= 0 and gap > best_gap:
                best_gap = gap
                best_i = i
        if best_i is None:
            return None, None
        return [t[2] for t in items[:best_i + 1]], [t[2] for t in items[best_i + 1:]]

    def find_v_cut(grp, tol, center_only=False):
        min_x, _, max_x, _ = group_bounds(grp)
        span_w = max(1e-6, max_x - min_x)
        items = sorted(
            ((sx(p) + max(1e-6, sw(p)) * tol, sx(p) + max(1e-6, sw(p)) * (1.0 - tol), p) for p in grp),
            key=lambda t: (t[0], t[1]),
        )
        best_i, best_unlock, best_score = None, -1, -1e9
        max_b = items[0][1]
        for i in range(len(items) - 1):
            if items[i][1] > max_b:
                max_b = items[i][1]
            gap = items[i + 1][0] - max_b
            if gap >= 0:
                cut_x = (max_b + items[i + 1][0]) * 0.5
                rel = (cut_x - min_x) / span_w
                if not center_only or (0.35 <= rel <= 0.65):
                    unlock = 0
                    if not center_only:
                        lg = [t[2] for t in items[:i + 1]]
                        rg = [t[2] for t in items[i + 1:]]
                        if len(lg) == 1 or find_h_cut(lg, 0.08)[0] is not None:
                            unlock += 1
                        if len(rg) == 1 or find_h_cut(rg, 0.08)[0] is not None:
                            unlock += 1
                    score = -abs(rel - 0.5) if center_only else gap
                    if unlock > best_unlock or (unlock == best_unlock and score > best_score):
                        best_unlock, best_score, best_i = unlock, score, i
        if best_i is None:
            return None, None
        return [t[2] for t in items[:best_i + 1]], [t[2] for t in items[best_i + 1:]]

    def find_container(grp):
        best_idx, best_area = None, -1.0
        for i, a in enumerate(grp):
            ax1, ay1, aw, ah = sx(a), sy(a), max(1e-6, sw(a)), max(1e-6, sh(a))
            ax2, ay2 = ax1 + aw, ay1 + ah
            area_a = aw * ah
            for j, b in enumerate(grp):
                if i == j:
                    continue
                bx1, by1, bw, bh = sx(b), sy(b), max(1e-6, sw(b)), max(1e-6, sh(b))
                bx2, by2 = bx1 + bw, by1 + bh
                area_b = bw * bh
                if area_a > area_b * 1.8:
                    iw = max(0.0, min(ax2, bx2) - max(ax1, bx1))
                    ih = max(0.0, min(ay2, by2) - max(ay1, by1))
                    if (iw * ih) / area_b >= 0.75:
                        if by1 <= ay1 + ah * 0.10 and bx2 >= ax2 - aw * 0.10:
                            return j
                        if area_a > best_area:
                            best_area, best_idx = area_a, i
        return best_idx

    def pick_irreducible(grp):
        min_x, min_y, max_x, max_y = group_bounds(grp)
        span_w = max(1e-6, max_x - min_x)
        span_h = max(1e-6, max_y - min_y)
        best_i, best_blk, best_sc = 0, 10**9, 1e9
        for i, p in enumerate(grp):
            px1, py1, pw, ph = sx(p), sy(p), max(1e-6, sw(p)), max(1e-6, sh(p))
            px2, py2 = px1 + pw, py1 + ph
            blk = 0
            for j, q in enumerate(grp):
                if i == j:
                    continue
                qx1, qy1, qw, qh = sx(q), sy(q), max(1e-6, sw(q)), max(1e-6, sh(q))
                qx2, qy2 = qx1 + qw, qy1 + qh
                x_ov = min(px2, qx2) - max(px1, qx1)
                y_ov = min(py2, qy2) - max(py1, qy1)
                above = (qy2 <= py1 + min(ph, qh) * 0.15) and (x_ov > min(pw, qw) * 0.10)
                right = (qx1 >= px2 - min(pw, qw) * 0.15) and (y_ov > min(ph, qh) * 0.15)
                if above or right:
                    blk += 1
            sc = ((py1 - min_y) / span_h) * 1.35 + ((max_x - px2) / span_w)
            if blk < best_blk or (blk == best_blk and sc < best_sc):
                best_blk, best_sc, best_i = blk, sc, i
        return best_i

    pmin_x, pmin_y, pmax_x, pmax_y = group_bounds(panels)
    page_w = max(1e-6, pmax_x - pmin_x)
    page_h = max(1e-6, pmax_y - pmin_y)
    is_spread = page_w > page_h * 1.15
    tols = (0.0, 0.08, 0.16)

    out = []
    def sort_grp(grp):
        if not grp:
            return
        if len(grp) == 1:
            out.append(grp[0])
            return
        if is_spread:
            gx1, _, gx2, _ = group_bounds(grp)
            if (gx2 - gx1) >= page_w * 0.80:
                lg, rg = find_v_cut(grp, 0.06, center_only=True)
                if lg and rg:
                    sort_grp(rg); sort_grp(lg); return
        for tol in tols:
            tg, bg = find_h_cut(grp, tol)
            if tg and bg:
                sort_grp(tg); sort_grp(bg); return
        for tol in tols:
            lg, rg = find_v_cut(grp, tol, center_only=False)
            if lg and rg:
                sort_grp(rg); sort_grp(lg); return
        idx = find_container(grp)
        if idx is None:
            idx = pick_irreducible(grp)
        out.append(grp[idx])
        sort_grp([p for k, p in enumerate(grp) if k != idx])

    sort_grp(panels)
    return out


def detect_panels_normalized(img: Image.Image) -> List[dict]:
    """Return ordered list of normalized [0..1] bubble-safe panel rects for an image."""
    with _LOCK:
        if not _ensure_daemon():
            return []
        g = img.convert("L")
        w, h = g.size
        sc = min(416.0 / max(1, w), 416.0 / max(1, h))
        nw, nh = max(1, int(round(w * sc))), max(1, int(round(h * sc)))
        g = g.resize((nw, nh), Image.BILINEAR)
        fd, pgm = tempfile.mkstemp(prefix="scribe_p_", suffix=".pgm")
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(f"P5\n{nw} {nh}\n255\n".encode())
                f.write(g.tobytes())
            s = socket.create_connection(("127.0.0.1", DAEMON_PORT), timeout=8.0)
            s.sendall(f"DETECT {pgm}\n".encode())
            data = b""
            while not data.endswith(b"\n"):
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
            s.close()
            raw = json.loads(data.decode())
            if not isinstance(raw, list) or len(raw) <= 1:
                return []
            return sort_reading_order(raw)
        except Exception:
            return []
        finally:
            try:
                os.remove(pgm)
            except OSError:
                pass
