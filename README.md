# tiny-manga-panel-detector

On-device neural manga panel detection for old e-readers (~22 MB peak RAM on a 2018 Kindle, no Python, no server).

[Live Demo (HF Space)](https://huggingface.co/spaces/skeha/tiny-manga-panel-detector) · [INT8 Weights (Hugging Face)](https://huggingface.co/skeha/tiny-manga-panel-detector) · [KOReader Plugin Zip](https://github.com/shreif0/tiny-manga-panel-detector/releases/latest/download/tinypanel.koplugin-armv7.zip)

<p align="center">
  <img src="assets/demo.gif" alt="Live panel-to-panel manga detection demo" width="820">
</p>

## Quick Start

**KOReader (Kindle / Kobo):**
1. Download [**tinypanel.koplugin-armv7.zip**](https://github.com/shreif0/tiny-manga-panel-detector/releases/latest/download/tinypanel.koplugin-armv7.zip) (`2.9 MB` — plugin, ARMv7 binary, and INT8 weights).
2. Unzip into `koreader/plugins/` and restart KOReader.
3. Open a `.cbz` / `.cbr` manga and double-tap any panel. *(Options in Tools → Tiny Manga Panel View.)*

**Developers / other readers** (`2.5 MB` INT8 weights are in [`models/`](models/)):
```sh
git clone https://github.com/shreif0/tiny-manga-panel-detector.git
cd tiny-manga-panel-detector
./daemon/build_x86_64.sh              # or ./daemon/build_armv7_static.sh
python3 demo/app.py                   # local panel-to-panel web demo
```

- **Detection:** INT8 NCNN port of `leoxs22/manga-panel-detector-yolo26n` in a `1.7 MB` static C++ daemon (`daemon/panel_daemon.cpp`).
- **Post-processing:** `<2 ms` C++ border expansion rescues overhanging speech bubbles; recursive X-Y cut (`reading_order/xy_cut.{lua,py}`) sorts panels RTL/LTR (22/22 edge cases).
- **Stock Kindles:** `kindle_kf8/inject_kf8_panels.py` bakes native Amazon KF8 Panel View into `.mobi` files.

## Benchmarks & Details

<details open>
<summary><b>Kindle Paperwhite 4 (1 GHz ARMv7, 490 MB RAM)</b></summary>
<br>
<table>
  <thead>
    <tr>
      <th align="left">Setup</th>
      <th align="right">Peak RAM</th>
      <th align="right">Idle RAM</th>
      <th align="right">Time / page</th>
      <th align="right">Page flip</th>
      <th align="center">Order</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td>Classic white-gutter CV</td>
      <td align="right">~12 MB</td>
      <td align="right">0 MB</td>
      <td align="right">0.40s</td>
      <td align="right">0.40s</td>
      <td align="center">5 / 14</td>
    </tr>
    <tr>
      <td>Python TFLite 640px</td>
      <td align="right">112 MB (OOM)</td>
      <td align="right">&mdash;</td>
      <td align="right">&mdash;</td>
      <td align="right">&mdash;</td>
      <td align="center">&mdash;</td>
    </tr>
    <tr>
      <td><b>320px INT8 (ours)</b></td>
      <td align="right"><b>21.9 MB</b></td>
      <td align="right"><b>8.7 MB</b></td>
      <td align="right"><b>0.60s</b></td>
      <td align="right"><b>0 ms*</b></td>
      <td align="center"><b>22 / 22</b></td>
    </tr>
    <tr>
      <td><b>416px INT8 (ours)</b></td>
      <td align="right"><b>32.0 MB</b></td>
      <td align="right"><b>9.8 MB</b></td>
      <td align="right"><b>1.01s</b></td>
      <td align="right"><b>0 ms*</b></td>
      <td align="center"><b>22 / 22</b></td>
    </tr>
  </tbody>
</table>
<sub>*3-page background preloader at <code>nice -n 15</code>. Disk size: <b>4.2 MB</b> (1.7 MB binary + 2.5 MB weights).</sub>
</details>

<details>
<summary><b>Daemon TCP Protocol</b></summary>
<br>

`panel_daemon <param> <bin> <imgsz> <port> [idle_secs]` on `127.0.0.1:<port>`: `PING` → `PONG`, `DETECT <page.pgm>` → JSON boxes `(x,y,w,h,rx,ry,rw,rh,c)`, `QUIT` → `OK`.
</details>

---

Base weights: [leoxs22/manga-panel-detector-yolo26n](https://huggingface.co/leoxs22/manga-panel-detector-yolo26n) ([Manga109-s](https://huggingface.co/datasets/hal-utokyo/Manga109-s)), quantized via [NCNN](https://github.com/Tencent/ncnn). Sample pages: *Give My Regards to Black Jack* / SHUHO SATO (`ブラックジャックによろしく` / `佐藤秀峰`, [densho810.com/free](https://densho810.com/free/)). AGPL-3.0.
