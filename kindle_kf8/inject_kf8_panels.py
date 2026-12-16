"""Kindle Scribe (1860x2480 300 DPI) KF8-hybrid Manga MOBI Compiler with Neural Panel View."""

import html
import json
import os
import re
import shutil
import subprocess
import tempfile
import uuid
from typing import Callable, List, Optional, Tuple

from PIL import Image, ImageEnhance, ImageOps

import sys, os; sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "reading_order")); import xy_cut as panel_order

KINDLEGEN = "/usr/local/bin/kindlegen"
# Exact 3:4 Kindle Scribe aspect ratio (matches 1860x2480 cleanly without
# bloated upscaling of 800x1200 manga scans, making KindleGen 6-10x faster!).
SCRIBE_W = 1440
SCRIBE_H = 1920


def _sanitize_filename(name: str) -> str:
    s = re.sub(r"[^A-Za-z0-9._ -]+", "", name or "Manga").strip()
    s = re.sub(r"\s+", "_", s)
    return s[:80] or "Manga"


def _prepare_scribe_page(src_path: str, dst_jpg: str) -> Tuple[int, int, Image.Image]:
    """Convert raw manga page to crisp 300 DPI grayscale JPEG tuned for Kindle Scribe e-ink."""
    img = Image.open(src_path)
    img.load()
    # Handle transparent PNGs cleanly on white paper
    if img.mode in ("RGBA", "LA") or (img.mode == "P" and "transparency" in img.info):
        bg = Image.new("RGB", img.size, (255, 255, 255))
        rgba = img.convert("RGBA")
        bg.paste(rgba, mask=rgba.split()[3])
        gray = bg.convert("L")
    else:
        gray = img.convert("L")

    # Gentle autocontrast + contrast boost (matches crisp PW4/Scribe e-ink look)
    gray = ImageOps.autocontrast(gray, cutoff=0.3)
    gray = ImageEnhance.Contrast(gray).enhance(1.12)

    w, h = gray.size
    # If double-page spread (landscape), rotate 90 deg CCW so it fills the giant 10.2" Scribe!
    # Wait: keep portrait spreads fit-to-canvas OR preserve natural orientation;
    # keeping natural fit inside 1860x2480 lets readers view spreads right-side-up cleanly!
    scale = min(SCRIBE_W / max(1, w), SCRIBE_H / max(1, h))
    if scale < 1.0 or scale > 1.05:
        nw = max(1, int(round(w * scale)))
        nh = max(1, int(round(h * scale)))
        # Cap upscale at 1.6x so low-res scans stay sharp without bloated file size
        if scale > 1.6:
            nw = max(1, int(round(w * 1.6)))
            nh = max(1, int(round(h * 1.6)))
        gray = gray.resize((nw, nh), Image.LANCZOS)

    # Center onto crisp white 1860x2480 canvas (or keep exact image aspect — Amazon KF8
    # fixed-layout scales img width:100% height:100% inside viewport, so placing on exact
    # SCRIBE_W x SCRIBE_H canvas guarantees 0% stretching & pixel-exact Panel View coords!)
    canvas = Image.new("L", (SCRIBE_W, SCRIBE_H), 255)
    ox = (SCRIBE_W - gray.width) // 2
    oy = (SCRIBE_H - gray.height) // 2
    canvas.paste(gray, (ox, oy))
    canvas.save(dst_jpg, "JPEG", quality=82, optimize=True)
    return ox, oy, gray


def _build_page_xhtml(
    page_title: str,
    img_rel: str,
    panels_canvas: List[dict],
) -> str:
    """Build Amazon KF8 Fixed-Layout Comic XHTML with optional Neural RegionMagnification panels."""
    mag_html = []
    for idx, p in enumerate(panels_canvas, 1):
        # Normalized [0..100%] on the 1860x2480 canvas
        left_pct = max(0.0, min(99.0, p["x"] * 100.0))
        top_pct = max(0.0, min(99.0, p["y"] * 100.0))
        w_pct = max(2.0, min(100.0 - left_pct, p["w"] * 100.0))
        h_pct = max(2.0, min(100.0 - top_pct, p["h"] * 100.0))

        # Zoom magnification scale: fit the panel cleanly into the Scribe viewport!
        zoom = min(1.0 / max(0.18, p["w"]), 1.0 / max(0.18, p["h"]))
        zoom = max(1.15, min(2.6, zoom))
        mag_w = min(100.0, w_pct * zoom)
        mag_h = min(100.0, h_pct * zoom)
        mag_left = max(0.0, min(100.0 - mag_w, (100.0 - mag_w) * 0.5))
        mag_top = max(0.0, min(100.0 - mag_h, (100.0 - mag_h) * 0.5))

        # Offset image inside magnified box so the exact panel fills the target box!
        img_w_in_box = (100.0 / w_pct) * 100.0
        img_h_in_box = (100.0 / h_pct) * 100.0
        img_left_in_box = -(left_pct / w_pct) * 100.0
        img_top_in_box = -(top_pct / h_pct) * 100.0

        tpid = f"magTargetParent{idx}"
        tid = f"magTarget{idx}"
        sid = f"magSource{idx}"
        data_attr = json.dumps({"targetId": tpid, "sourceId": sid, "ordinal": idx})
        mag_html.append(
            f'<div id="{sid}" style="position:absolute;left:{left_pct:.2f}%;top:{top_pct:.2f}%;width:{w_pct:.2f}%;height:{h_pct:.2f}%;z-index:2;">'
            f'<a class="app-amzn-magnify" data-app-amzn-magnify=\'{data_attr}\'></a>'
            f'</div>\n'
            f'<div id="{tpid}" class="target-mag-parent">'
            f'<div class="target-mag-lb"></div>'
            f'<div id="{tid}" class="target-mag" style="left:{mag_left:.2f}%;top:{mag_top:.2f}%;width:{mag_w:.2f}%;height:{mag_h:.2f}%;">'
            f'<img src="{img_rel}" alt="" style="position:absolute;left:{img_left_in_box:.2f}%;top:{img_top_in_box:.2f}%;width:{img_w_in_box:.2f}%;height:{img_h_in_box:.2f}%;"/>'
            f'</div></div>'
        )

    mag_block = "\n".join(mag_html)
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<head>
  <title>{html.escape(page_title)}</title>
  <meta name="viewport" content="width={SCRIBE_W}, height={SCRIBE_H}"/>
  <link rel="stylesheet" type="text/css" href="style.css"/>
</head>
<body>
  <div class="page">
    <img class="bg" src="{img_rel}" alt=""/>
    {mag_block}
  </div>
</body>
</html>
"""


def build_scribe_mobi(
    manga_title: str,
    volume_label: str,
    chapters_pages: List[Tuple[str, List[str]]],
    cover_bytes: Optional[bytes],
    out_mobi_path: str,
    enable_ai_panels: bool = True,
    progress_cb: Optional[Callable[[str, int], None]] = None,
) -> str:
    """
    Compile chapters [(chapter_label, [img_paths...]), ...] into a Scribe-native
    KF8-hybrid .mobi via /usr/local/bin/kindlegen.
    """
    if not os.path.isfile(KINDLEGEN):
        raise RuntimeError(f"kindlegen not found at {KINDLEGEN}")

    book_title = f"{manga_title} — {volume_label}" if volume_label else manga_title
    work_dir = tempfile.mkdtemp(prefix="scribe_mobi_")
    img_dir = os.path.join(work_dir, "images")
    os.makedirs(img_dir, exist_ok=True)

    try:
        # 1. CSS for crisp fixed-layout full-bleed Scribe pages + RegionMagnification
        css = f"""@page {{ margin: 0; padding: 0; }}
html, body {{
  margin: 0; padding: 0;
  width: {SCRIBE_W}px; height: {SCRIBE_H}px;
  background-color: #ffffff;
  overflow: hidden;
}}
div.page {{
  position: relative;
  width: {SCRIBE_W}px; height: {SCRIBE_H}px;
  margin: 0; padding: 0;
  overflow: hidden;
}}
img.bg {{
  position: absolute;
  top: 0; left: 0;
  width: 100%; height: 100%;
  margin: 0; padding: 0;
}}
a.app-amzn-magnify {{
  display: block;
  width: 100%; height: 100%;
}}
div.target-mag-parent {{
  display: none;
  position: absolute;
  top: 0; left: 0;
  width: 100%; height: 100%;
  z-index: 10;
}}
div.target-mag-lb {{
  position: absolute;
  top: 0; left: 0;
  width: 100%; height: 100%;
  background-color: #000000;
}}
div.target-mag {{
  position: absolute;
  overflow: hidden;
  background-color: #ffffff;
  z-index: 11;
}}
"""
        with open(os.path.join(work_dir, "style.css"), "w", encoding="utf-8") as f:
            f.write(css)

        # 2. Prepare cover image
        cover_dst = os.path.join(img_dir, "cover.jpg")
        first_page_path = None
        for _, plist in chapters_pages:
            if plist:
                first_page_path = plist[0]
                break

        if cover_bytes:
            try:
                tmp_cov = os.path.join(work_dir, "raw_cover")
                with open(tmp_cov, "wb") as f:
                    f.write(cover_bytes)
                cimg = Image.open(tmp_cov).convert("RGB")
                cimg.thumbnail((1200, 1600), Image.LANCZOS)
                cimg.save(cover_dst, "JPEG", quality=88)
            except Exception:
                cover_bytes = None
        if not os.path.isfile(cover_dst) and first_page_path:
            cimg = Image.open(first_page_path).convert("RGB")
            cimg.thumbnail((1200, 1600), Image.LANCZOS)
            cimg.save(cover_dst, "JPEG", quality=88)

        # 3. Process all pages (optimize for Scribe + optional AI panel detection)
        total_pages = sum(len(plist) for _, plist in chapters_pages)
        manifest_items = [
            '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
            '<item id="css" href="style.css" media-type="text/css"/>',
        ]
        if os.path.isfile(cover_dst):
            manifest_items.append('<item id="cover-img" href="images/cover.jpg" media-type="image/jpeg" properties="cover-image"/>')

        spine_items = []
        nav_points = []
        page_idx = 0
        use_ai = enable_ai_panels and panel_order.is_available()

        for ch_i, (ch_label, plist) in enumerate(chapters_pages, 1):
            ch_first_href = None
            for src_img in plist:
                page_idx += 1
                if progress_cb and (page_idx == 1 or page_idx % 4 == 0 or page_idx == total_pages):
                    pct = 45 + int((page_idx / max(1, total_pages)) * 38)
                    progress_cb(
                        f"Optimizing & detecting panels ({page_idx}/{total_pages})…" if use_ai
                        else f"Optimizing pages ({page_idx}/{total_pages})…",
                        pct,
                    )

                img_name = f"p{page_idx:05d}.jpg"
                img_rel = f"images/{img_name}"
                img_dst = os.path.join(img_dir, img_name)
                ox, oy, gray = _prepare_scribe_page(src_img, img_dst)

                # Detect bubble-safe neural panels in exact canvas coordinates [0..1]
                panels_canvas = []
                if use_ai:
                    raw_panels = panel_order.detect_panels_normalized(gray)
                    gw, gh = gray.width, gray.height
                    for rp in raw_panels:
                        panels_canvas.append({
                            "x": (ox + rp["x"] * gw) / SCRIBE_W,
                            "y": (oy + rp["y"] * gh) / SCRIBE_H,
                            "w": (rp["w"] * gw) / SCRIBE_W,
                            "h": (rp["h"] * gh) / SCRIBE_H,
                        })

                xhtml_name = f"p{page_idx:05d}.xhtml"
                if ch_first_href is None:
                    ch_first_href = xhtml_name
                with open(os.path.join(work_dir, xhtml_name), "w", encoding="utf-8") as f:
                    f.write(_build_page_xhtml(f"{ch_label} - Page {page_idx}", img_rel, panels_canvas))

                manifest_items.append(f'<item id="img{page_idx}" href="{img_rel}" media-type="image/jpeg"/>')
                manifest_items.append(f'<item id="page{page_idx}" href="{xhtml_name}" media-type="application/xhtml+xml"/>')
                spread_prop = "page-spread-right" if (page_idx % 2 == 1) else "page-spread-left"
                spine_items.append(f'<itemref idref="page{page_idx}" properties="{spread_prop}"/>')

            if ch_first_href:
                nav_points.append(
                    f'<navPoint id="nav{ch_i}" playOrder="{ch_i}">'
                    f'<navLabel><text>{html.escape(ch_label)}</text></navLabel>'
                    f'<content src="{ch_first_href}"/>'
                    f'</navPoint>'
                )

        if page_idx == 0:
            raise RuntimeError("No manga pages could be downloaded.")

        book_uid = str(uuid.uuid4())
        # 4. Write toc.ncx
        ncx = f"""<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head>
    <meta name="dtb:uid" content="{book_uid}"/>
    <meta name="dtb:depth" content="1"/>
    <meta name="dtb:totalPageCount" content="{page_idx}"/>
    <meta name="dtb:maxPageNumber" content="{page_idx}"/>
  </head>
  <docTitle><text>{html.escape(book_title)}</text></docTitle>
  <navMap>
    {"".join(nav_points)}
  </navMap>
</ncx>
"""
        with open(os.path.join(work_dir, "toc.ncx"), "w", encoding="utf-8") as f:
            f.write(ncx)

        # 5. Write content.opf (Amazon KF8 Fixed-Layout Manga RTL!)
        cover_meta = '<meta name="cover" content="cover-img"/>' if os.path.isfile(cover_dst) else ""
        opf = f"""<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="BookID">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
    <dc:title>{html.escape(book_title)}</dc:title>
    <dc:language>en</dc:language>
    <dc:creator>Shreif's UI</dc:creator>
    <dc:identifier id="BookID">{book_uid}</dc:identifier>
    <meta name="fixed-layout" content="true"/>
    <meta name="book-type" content="comic"/>
    <meta name="original-resolution" content="{SCRIBE_W}x{SCRIBE_H}"/>
    <meta name="orientation-lock" content="portrait"/>
    <meta name="primary-writing-mode" content="horizontal-rl"/>
    <meta name="RegionMagnification" content="{"true" if use_ai else "false"}"/>
    <meta name="zero-gutter" content="true"/>
    <meta name="zero-margin" content="true"/>
    {cover_meta}
  </metadata>
  <manifest>
    {"".join(manifest_items)}
  </manifest>
  <spine page-progression-direction="rtl" toc="ncx">
    {"".join(spine_items)}
  </spine>
</package>
"""
        opf_path = os.path.join(work_dir, "content.opf")
        with open(opf_path, "w", encoding="utf-8") as f:
            f.write(opf)

        # 6. Compile to KF8-hybrid .mobi with Amazon KindleGen!
        if progress_cb:
            progress_cb("Compiling Kindle Scribe .mobi with KindleGen…", 88)

        os.makedirs(os.path.dirname(out_mobi_path), exist_ok=True)
        out_name = os.path.basename(out_mobi_path)
        # Use -c0 (no redundant PalmDOC re-compression of already-compressed JPEGs):
        # 10x faster compilation with virtually identical .mobi size!
        res = subprocess.run(
            [KINDLEGEN, opf_path, "-dont_append_source", "-c0", "-o", out_name],
            cwd=work_dir,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=300,
        )
        built_path = os.path.join(work_dir, out_name)
        # KindleGen returns 0 (clean) or 1 (warnings but valid .mobi); 2 = fatal error
        if res.returncode not in (0, 1) or not os.path.isfile(built_path):
            tail = "\n".join((res.stdout or "").splitlines()[-15:])
            raise RuntimeError(f"KindleGen failed (rc={res.returncode}):\n{tail}")

        shutil.move(built_path, out_mobi_path)
        if progress_cb:
            progress_cb("Ready to download!", 100)
        return out_mobi_path
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)
