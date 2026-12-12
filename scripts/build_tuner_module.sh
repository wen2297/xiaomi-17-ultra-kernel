#!/usr/bin/env bash
set -euo pipefail

# Build static ARM64 nezha_touchctl binary and package NezhaTuner-SM8850-KSU.zip

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${1:?Usage: $0 <dist_dir>}"
MOD_SRC="$REPO_ROOT/module/nezha-tuner"
STAGE_DIR="$DIST_DIR/nezha-tuner-stage"
OUT_ZIP="$DIST_DIR/NezhaTuner-SM8850-KSU.zip"

mkdir -p "$DIST_DIR"
rm -rf "$STAGE_DIR" "$OUT_ZIP"
mkdir -p "$STAGE_DIR/bin"

echo "[+] Compiling static ARM64 nezha_touchctl..."
if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
  aarch64-linux-gnu-gcc -static -Os -Wall -Wextra -s \
    "$MOD_SRC/src/nezha_touchctl.c" \
    -o "$STAGE_DIR/bin/nezha_touchctl"
else
  echo "[ERROR] aarch64-linux-gnu-gcc not found! Please install gcc-aarch64-linux-gnu." >&2
  exit 1
fi

file "$STAGE_DIR/bin/nezha_touchctl" | grep -q 'ARM aarch64' || {
  echo "[ERROR] nezha_touchctl is not ARM aarch64!" >&2
  file "$STAGE_DIR/bin/nezha_touchctl" >&2
  exit 1
}

cp -f "$MOD_SRC/module.prop" \
      "$MOD_SRC/customize.sh" \
      "$MOD_SRC/service.sh" \
      "$MOD_SRC/action.sh" \
      "$MOD_SRC/uninstall.sh" \
      "$MOD_SRC/nezha-tunerd.sh" \
      "$MOD_SRC/games.list" \
      "$MOD_SRC/videos.list" \
      "$MOD_SRC/tw_apps.list" \
      "$STAGE_DIR/"

chmod 755 "$STAGE_DIR/bin/nezha_touchctl" \
          "$STAGE_DIR/customize.sh" \
          "$STAGE_DIR/service.sh" \
          "$STAGE_DIR/action.sh" \
          "$STAGE_DIR/uninstall.sh" \
          "$STAGE_DIR/nezha-tunerd.sh"

pushd "$STAGE_DIR" >/dev/null
zip -r9 -q "$OUT_ZIP" .
popd >/dev/null

unzip -t "$OUT_ZIP" >/dev/null
rm -rf "$STAGE_DIR"

echo "[+] Built Official KernelSU companion module: $OUT_ZIP"
ls -lh "$OUT_ZIP"
