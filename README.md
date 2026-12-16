# tiny-manga-panel-detector

On-device neural manga panel detection for old e-readers. Runs on a 2018 Kindle Paperwhite 4 (1 GHz single-core ARMv7, 490 MB RAM) in ~22 MB peak RAM, no Python, no server.

<p align="center">
  <img src="assets/demo.gif" alt="Live panel-to-panel manga detection demo" width="820">
</p>

## Quick Start

### KOReader (Kindle / Kobo)

1. Download [**tinypanel.koplugin-armv7.zip**](https://github.com/shreif0/tiny-manga-panel-detector/releases/latest/download/tinypanel.koplugin-armv7.zip) (`2.9 MB` — plugin, static ARMv7 engine, and INT8 weights all bundled).
2. Unzip `tinypanel.koplugin/` into `koreader/plugins/` and restart KOReader.
3. Open any `.cbz` / `.cbr` manga and **double-tap any panel** to read panel-by-panel.

Options (`320px Fast` vs `416px Best`, black eye-comfort margins) live under **Tools → Tiny Manga Panel View**. Pinch to zoom, long-press center to peek at the full page, double-tap again to exit.

### Developers / Other Readers

The `2.5 MB` INT8 NCNN weights are committed directly in [`models/`](models/), so `git clone` gets everything in one shot:

```sh
git clone https://github.com/shreif0/tiny-manga-panel-detector.git
cd tiny-manga-panel-detector

# Build native x86_64 or static ARMv7 daemon (or grab prebuilt binaries in Releases)
./daemon/build_x86_64.sh
# ./daemon/build_armv7_static.sh

# Run the 22-case reading-order test suite
lua reading_order/bench_order_22.lua

# Run the live panel-to-panel web demo locally
python3 demo/app.py
```

## How it works

- **Detection:** `leoxs22/manga-panel-detector-yolo26n` quantized to INT8 in NCNN (`models/`), running in a persistent `1.7 MB` static C++ daemon (`daemon/panel_daemon.cpp`) so KOReader (LuaJIT) doesn't need Python or system libraries.
- **Speech bubbles:** Raw YOLO slices overhanging text bubbles in half. After inference, `panel_daemon.cpp` scans the already-loaded grayscale image for text blobs crossing a panel edge and widens only that edge (`<2 ms`, zero extra RAM). Emits both the expanded crop `(x, y, w, h)` and the untouched YOLO box `(rx, ry, rw, rh)`.
- **Reading order:** Recursive X-Y cut with 1-step lookahead on the raw YOLO boxes (`reading_order/xy_cut.lua` and `xy_cut.py`). Passes 22/22 edge cases (spreads, slanted cuts, 10-panel pages, corner insets).
- **Non-jailbroken Kindles:** `kindle_kf8/inject_kf8_panels.py` bakes native Amazon KF8 `RegionMagnification` panels into `.mobi` files for stock Kindle Scribes / Paperwhites.

## Benchmarks & Details

<details open>
<summary><b>Kindle Paperwhite 4 Hardware (1 GHz Cortex-A9 ARMv7, 490 MB RAM)</b></summary>
<br>
<table>
  <thead>
    <tr>
      <th align="left">Setup</th>
      <th align="right">Peak RAM</th>
      <th align="right">Idle RAM</th>
      <th align="right">Time / page</th>
      <th align="right">Page flip</th>
      <th align="center">Reading order</th>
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
<sub>*Preloads 3 pages ahead in the background at <code>nice -n 15</code>, so page flips never wait on inference. Total footprint: <b>4.2 MB</b> (1.7 MB static ARMv7 binary + 2.5 MB INT8 weights).</sub>
</details>

<details>
<summary><b>Daemon TCP Protocol</b></summary>
<br>

```sh
panel_daemon <param_path> <bin_path> <imgsz> <tcp_port> [idle_secs=180]
```

Line-oriented TCP on `127.0.0.1:<port>`:
- `PING` → `PONG`
- `DETECT /path/to/page.pgm` → JSON array `[{"x":...,"y":...,"w":...,"h":...,"rx":...,"ry":...,"rw":...,"rh":...,"c":...}]`
- `QUIT` → `OK`

</details>

## Credits / License

- Base model: [leoxs22/manga-panel-detector-yolo26n](https://huggingface.co/leoxs22/manga-panel-detector-yolo26n) (trained on [Manga109-s](https://huggingface.co/datasets/hal-utokyo/Manga109-s)), quantized to INT8 with [NCNN](https://github.com/Tencent/ncnn).
- Demo sample pages: *Give My Regards to Black Jack* by **SHUHO SATO** (`ブラックジャックによろしく` / `佐藤秀峰`), used under the official secondary-use free license ([densho810.com/free](https://densho810.com/free/)).
- License: AGPL-3.0.
