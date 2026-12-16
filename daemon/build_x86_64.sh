#!/usr/bin/env bash
# Build native x86_64 panel_daemon against local NCNN install.
set -euo pipefail

NCNN_INC="${NCNN_INC:-/usr/include/ncnn}"
NCNN_LIB="${NCNN_LIB:--lncnn}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="$SCRIPT_DIR/build"
mkdir -p "$OUT_DIR"

g++ -O3 -DNDEBUG -std=c++17 \
  -I"$NCNN_INC" \
  "$SCRIPT_DIR/panel_daemon.cpp" \
  $NCNN_LIB -lpthread -lm \
  -o "$OUT_DIR/panel_daemon_x86_64"

ls -lh "$OUT_DIR/panel_daemon_x86_64"
