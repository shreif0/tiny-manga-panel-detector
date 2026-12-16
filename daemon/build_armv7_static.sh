#!/usr/bin/env bash
# Cross-compile static ARMv7-A (Cortex-A9 + NEONv1, musl) panel_daemon for Kindle PW4/Kobo.
# Requirements:
#   - zig (0.13.0+) in PATH or ZIG=/path/to/zig
#   - ARMv7 static libncnn.a built with the same zig target:
#       NCNN_INC=/path/to/ncnn/include/ncnn
#       NCNN_LIB=/path/to/build_ncnn_armv7/src/libncnn.a
set -euo pipefail

ZIG="${ZIG:-zig}"
NCNN_INC="${NCNN_INC:?Set NCNN_INC to your ARMv7 NCNN headers directory}"
NCNN_LIB="${NCNN_LIB:?Set NCNN_LIB to your ARMv7 libncnn.a}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="$SCRIPT_DIR/build"
mkdir -p "$OUT_DIR"

"$ZIG" c++ -target arm-linux-musleabihf -mcpu=cortex_a9+neon \
  -O3 -DNDEBUG -static \
  -I"$NCNN_INC" \
  "$SCRIPT_DIR/panel_daemon.cpp" \
  "$NCNN_LIB" \
  -lpthread -lm \
  -o "$OUT_DIR/panel_daemon_armv7"

ls -lh "$OUT_DIR/panel_daemon_armv7"
