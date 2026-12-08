#!/usr/bin/env bash
set -euo pipefail

# Sync MiCode/Xiaomi_Kernel_OpenSource (popsicle-w-oss) reference metadata
# for Xiaomi 17 Ultra (nezha / SM8850 / HyperOS 4).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

WORKDIR="${1:?Usage: $0 <workspace_dir> <manifest_output_file>}"
OUT_MANIFEST="${2:?Usage: $0 <workspace_dir> <manifest_output_file>}"

MICODE_DIR="$WORKDIR/micode-popsicle-w-oss"
rm -rf "$MICODE_DIR"

echo "[+] Cloning MiCode reference ($MICODE_BRANCH)..."
git clone --depth=1 --branch "$MICODE_BRANCH" "$MICODE_REPO" "$MICODE_DIR"

MICODE_SHA="$(git -C "$MICODE_DIR" rev-parse HEAD)"
MICODE_DATE="$(git -C "$MICODE_DIR" log -1 --format=%ci)"
MICODE_SUBJECT="$(git -C "$MICODE_DIR" log -1 --format=%s)"
ACK_SHA_CONTENT="$(cat "$MICODE_DIR/android/ACK_SHA" 2>/dev/null || echo 'N/A')"
CLANG_CONST="$(grep '^CLANG_VERSION=' "$MICODE_DIR/build.config.constants" 2>/dev/null || echo 'N/A')"

mkdir -p "$(dirname "$OUT_MANIFEST")"
{
  echo "=== MiCode Xiaomi SM8850 Reference Manifest ==="
  echo "Repository: $MICODE_REPO"
  echo "Branch: $MICODE_BRANCH"
  echo "Commit: $MICODE_SHA"
  echo "Date: $MICODE_DATE"
  echo "Subject: $MICODE_SUBJECT"
  echo "Toolchain Constant: $CLANG_CONST"
  echo ""
  echo "--- android/ACK_SHA ---"
  echo "$ACK_SHA_CONTENT"
  echo ""
  echo "--- configs/popsicle_perf.bzl ---"
  cat "$MICODE_DIR/configs/popsicle_perf.bzl" 2>/dev/null || echo "(not found)"
  echo ""
  echo "--- drivers/xiaomi modules ---"
  ls -1 "$MICODE_DIR/drivers/xiaomi" 2>/dev/null || echo "(not found)"
} > "$OUT_MANIFEST"

echo "[+] MiCode reference synced: $MICODE_SHA ($MICODE_BRANCH)"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "MICODE_COMMIT=$MICODE_SHA" >> "$GITHUB_ENV"
fi
