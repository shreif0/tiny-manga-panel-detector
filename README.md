# tiny-manga-panel-detector

On-device neural manga panel detection for old e-readers. Runs on a 2018 Kindle Paperwhite 4 (1 GHz single-core ARMv7, 490 MB RAM) in ~22 MB peak RAM, no Python, no server.

[Prebuilt ARMv7 / x86_64 binaries + INT8 weights (v0.1.0)](https://github.com/shreif0/tiny-manga-panel-detector/releases/tag/v0.1.0)

<p align="center">
  <img src="assets/demo.gif" alt="Live panel-to-panel manga detection demo" width="820">
</p>

## Numbers (Kindle PW4, 1 GHz Cortex-A9)

| setup | peak RAM | idle RAM | time / page | page flip | reading order |
| :--- | ---: | ---: | ---: | ---: | :---: |
| white-gutter CV | ~12 MB | 0 MB | 0.40s | 0.40s | 5 / 14 |
| Python TFLite 640px | 112 MB (OOM) | - | - | - | - |
| **320px INT8 (ours)** | **21.9 MB** | **8.7 MB** | **0.60s** | **0 ms*** | **22 / 22** |
| **416px INT8 (ours)** | **32.0 MB** | **9.8 MB** | **1.01s** | **0 ms*** | **22 / 22** |

*\*runs 3 pages ahead in the background at `nice -n 15`, so flipping pages doesn't block.*

Disk size: **4.2 MB** (`1.7 MB` static C++ binary + `2.5 MB` INT8 weights).

## How it works

- **Detection:** `leoxs22/manga-panel-detector-yolo26n` quantized to INT8 with NCNN, running in a persistent C++ daemon (`daemon/panel_daemon.cpp`) over localhost TCP.
- **Speech bubbles:** raw YOLO cuts overhanging text bubbles in half. After inference, `panel_daemon.cpp` checks the already-loaded grayscale image for text blobs crossing a panel border and widens only that edge (`<2 ms`, no extra RAM). Emits both the expanded crop `(x, y, w, h)` and the raw YOLO box `(rx, ry, rw, rh)`.
- **Reading order:** recursive X-Y cut with 1-step lookahead on the raw YOLO boxes (so bubble expansion doesn't mess up the sort). Passes 22/22 layout edge cases (spreads, slanted cuts, 10-panel pages, corner insets). Same algorithm in Lua (`reading_order/xy_cut.lua`) and Python (`reading_order/xy_cut.py`).
- **Demo:** minimalist live panel-to-panel web demo (`demo/app.py`) reading real `/proc/<pid>/status` memory from `panel_daemon`.

## Quick start

```sh
# 1. Build native x86_64 daemon (needs libncnn)
./daemon/build_x86_64.sh

# 2. Or cross-compile static ARMv7 binary for Kindle (needs zig + ARMv7 libncnn.a)
./daemon/build_armv7_static.sh

# 3. Run the 22-case reading-order test suite
lua reading_order/bench_order_22.lua
```

## Protocol

```text
panel_daemon <param_path> <bin_path> <imgsz> <tcp_port> [idle_secs=180]
```

Line-oriented TCP on `127.0.0.1:<port>`:
- `PING` -> `PONG`
- `DETECT /path/to/page.pgm` -> JSON array `[{"x":...,"y":...,"w":...,"h":...,"rx":...,"ry":...,"rw":...,"rh":...,"c":...}]`
- `QUIT` -> `OK`

## Credits / License

- Base model: [leoxs22/manga-panel-detector-yolo26n](https://huggingface.co/leoxs22/manga-panel-detector-yolo26n) (trained on [Manga109-s](https://huggingface.co/datasets/hal-utokyo/Manga109-s)), quantized to INT8 with [NCNN](https://github.com/Tencent/ncnn).
- Demo sample pages: *Give My Regards to Black Jack* by **SHUHO SATO** (`ブラックジャックによろしく` / `佐藤秀峰`), used under the official secondary-use free license ([densho810.com/free](https://densho810.com/free/)).
- License: AGPL-3.0.
