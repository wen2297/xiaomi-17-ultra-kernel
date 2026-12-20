#!/usr/bin/env bash
set -euo pipefail

# Build static ARM64 nezha_touchctl binary and package NezhaTuner-SM8850-KSU.zip (v2.2.0 + WebUI)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${1:?Usage: $0 <dist_dir>}"
MOD_SRC="$REPO_ROOT/module/nezha-tuner"
STAGE_DIR="$DIST_DIR/nezha-tuner-stage"
OUT_ZIP="$DIST_DIR/NezhaTuner-SM8850-KSU.zip"

mkdir -p "$DIST_DIR"
rm -rf "$STAGE_DIR" "$OUT_ZIP"
mkdir -p "$STAGE_DIR/bin"

echo "[+] Compiling static ARM64 nezha_touchctl (nezha-w-oss calibrated)..."
if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
  aarch64-linux-gnu-gcc -static -Os -Wall -Wextra -Werror -s \
    "$MOD_SRC/src/nezha_touchctl.c" \
    -o "$STAGE_DIR/bin/nezha_touchctl"
else
  echo "[ERROR] aarch64-linux-gnu-gcc not found! Please install gcc-aarch64-linux-gnu." >&2
  exit 1
fi

TOUCHCTL_INFO="$(file "$STAGE_DIR/bin/nezha_touchctl")"
if ! grep -q 'ARM aarch64' <<<"$TOUCHCTL_INFO"; then
  echo "[ERROR] nezha_touchctl is not ARM aarch64!" >&2
  echo "$TOUCHCTL_INFO" >&2
  exit 1
fi

cp -f "$MOD_SRC/module.prop" \
      "$MOD_SRC/customize.sh" \
      "$MOD_SRC/post-fs-data.sh" \
      "$MOD_SRC/service.sh" \
      "$MOD_SRC/action.sh" \
      "$MOD_SRC/uninstall.sh" \
      "$MOD_SRC/nezha-tunerd.sh" \
      "$MOD_SRC/games.list" \
      "$MOD_SRC/games_heavy.list" \
      "$MOD_SRC/videos.list" \
      "$MOD_SRC/tw_apps.list" \
      "$MOD_SRC/tw_finance.list" \
      "$STAGE_DIR/"

if [[ -d "$MOD_SRC/webroot" ]]; then
  cp -a "$MOD_SRC/webroot" "$STAGE_DIR/webroot"
fi

chmod 755 "$STAGE_DIR/bin/nezha_touchctl" \
          "$STAGE_DIR/customize.sh" \
          "$STAGE_DIR/post-fs-data.sh" \
          "$STAGE_DIR/service.sh" \
          "$STAGE_DIR/action.sh" \
          "$STAGE_DIR/uninstall.sh" \
          "$STAGE_DIR/nezha-tunerd.sh"

pushd "$STAGE_DIR" >/dev/null
zip -r9 -q "$OUT_ZIP" .
popd >/dev/null

unzip -t "$OUT_ZIP" >/dev/null
rm -rf "$STAGE_DIR"

echo "[+] Built NezhaTuner v2.2.0 companion module (with WebUI): $OUT_ZIP"
ls -lh "$OUT_ZIP"
