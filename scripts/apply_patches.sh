#!/usr/bin/env bash
set -euo pipefail

# Strict patch applier for Xiaomi 17 Ultra (nezha / SM8850)
# Uses reverse dry-run detection; aborts immediately on any conflict or .rej file.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
KERNEL_VARIANT="${KERNEL_VARIANT:-hyperos}"
LZ4_ZSTD_ENABLE="${LZ4_ZSTD_ENABLE:-true}"
BBRV3_ENABLE="${BBRV3_ENABLE:-true}"
QPACE_EXP="${QPACE_EXP:-false}"
BBG_ENABLE="${BBG_ENABLE:-${BASEBAND_GUARD:-false}}"

XIAOMI_REQUIRED_ONLY="${XIAOMI_REQUIRED_ONLY:-false}"

echo "[+] Patch flags: required_only=${XIAOMI_REQUIRED_ONLY} variant=${KERNEL_VARIANT} LZ4_ZSTD=${LZ4_ZSTD_ENABLE} BBRV3=${BBRV3_ENABLE} QPACE_EXP=${QPACE_EXP} BBG=${BBG_ENABLE}"

apply_strict_patch() {
  local label="$1"
  local patch_file="$2"
  echo "[+] Checking patch: ${label} ($(basename "$patch_file"))..."

  if patch -p1 -R --dry-run -s -f < "$patch_file" >/dev/null 2>&1; then
    echo "    -> Already applied upstream/locally (reverse dry-run succeeded), skipping."
    return 0
  fi

  if ! patch -p1 --dry-run -N -F 2 < "$patch_file"; then
    echo "[ERROR] Patch conflict detected for: ${label} (${patch_file})" >&2
    exit 1
  fi

  patch -p1 -N -F 2 < "$patch_file"

  local rej_files
  rej_files="$(find . -name '*.rej' -print)"
  if [[ -n "$rej_files" ]]; then
    echo "[ERROR] Reject file(s) generated while applying ${label}:" >&2
    echo "$rej_files" >&2
    exit 1
  fi
}

pushd "$COMMON_DIR" >/dev/null

# 1. Xiaomi SM8850 DRM clone validation bypass (mandatory for both HyperOS & AOSP vendor_dlkm)
if grep -q 'bypassing clone validation for crtc' drivers/gpu/drm/drm_atomic_helper.c; then
  echo "[+] Xiaomi SM8850 DRM clone validation bypass already present, skipping."
else
  apply_strict_patch "Xiaomi SM8850 DRM clone validation bypass" \
    "$REPO_ROOT/patches/xiaomi-sm8850/0001-drm-bypass-clone-validation.patch"
fi

# 2. Xiaomi SM8850 DMV debug vendor hooks (required on 6.12.23; already upstream in 6.12.69+)
if [[ ! -f include/trace/hooks/dmv_debug.h ]]; then
  echo "[+] Installing Xiaomi SM8850 DMV debug vendor hooks..."
  cp "$REPO_ROOT/patches/xiaomi-sm8850/dmv_debug.h" include/trace/hooks/dmv_debug.h
  if ! grep -q '<trace/hooks/dmv_debug.h>' drivers/android/vendor_hooks.c; then
    sed -i '/#include <trace\/hooks\/usb.h>/a #include <trace\/hooks\/dmv_debug.h>' drivers/android/vendor_hooks.c
  fi
  for sym in \
    android_vh_handle_add_fec_mismatch_blks \
    android_vh_handle_data_error \
    android_vh_handle_metadata_error \
    android_vh_handle_add_skipped_blks \
    android_vh_handle_add_blks_map \
    android_vh_handle_get_b_info; do
    if ! grep -q "EXPORT_TRACEPOINT_SYMBOL_GPL(${sym})" drivers/android/vendor_hooks.c; then
      echo "EXPORT_TRACEPOINT_SYMBOL_GPL(${sym});" >> drivers/android/vendor_hooks.c
    fi
  done
else
  echo "[+] DMV debug vendor hooks already present upstream, skipping."
fi

if [[ "$XIAOMI_REQUIRED_ONLY" == "true" ]]; then
  echo "[+] XIAOMI_REQUIRED_ONLY=true: only mandatory Xiaomi SM8850 boot patches applied; skipping optional patches."
  popd >/dev/null
  exit 0
fi

# 3. LZ4 1.10.0 (with ARMv8 lz4armv8.S) + ZSTD 1.5.7 performance upgrade patches
if [[ "$LZ4_ZSTD_ENABLE" == "true" ]]; then
  apply_strict_patch "LZ4 1.10.0 + ARMv8 ASM upgrade" "$REPO_ROOT/patches/zram/001-lz4.patch"
  apply_strict_patch "ZSTD 1.5.7 upgrade" "$REPO_ROOT/patches/zram/002-zstd.patch"
fi

# 4. CVE-2026-43499 + CVE-2026-53166 (commit 74e144274af3) rtmutex security fix
echo "[+] Checking CVE-2026-43499 + CVE-2026-53166 rtmutex fix..."
if grep -q 'struct task_struct \*waiter_task = waiter->task;' kernel/locking/rtmutex.c && \
   grep -q 'if (unlikely(ret < 0))' kernel/locking/rtmutex_api.c; then
  echo "    -> CVE-2026-43499 + CVE-2026-53166 already present upstream, skipping."
else
  apply_strict_patch "CVE-2026-43499 + CVE-2026-53166 rtmutex fix" \
    "$REPO_ROOT/patches/common/0002-cve-2026-43499-rtmutex-6.12.patch"
fi

# 5. KMI-safe BBRv3 (standalone tcp_bbr3 alongside bbr & cubic)
if [[ "$BBRV3_ENABLE" == "true" ]]; then
  apply_strict_patch "KMI-safe TCP BBRv3 (tcp_bbr3)" \
    "$REPO_ROOT/patches/common/0003-tcp-bbrv3-6.12.patch"
fi

# 6. Experimental Qualcomm SM8850 (canoe) QPaCE hardware page compression binding
if [[ "$QPACE_EXP" == "true" ]]; then
  apply_strict_patch "SM8850 QPaCE experimental platform binding" \
    "$REPO_ROOT/patches/qpace/0001-qpace-canoe-sm8850-exp.patch"
fi

# 7. AOSP / Custom ROM specific patches (NTSync unlock for Winlator/Proton)
if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
  apply_strict_patch "AOSP NTSync (/dev/ntsync) unlock" \
    "$REPO_ROOT/patches/aosp/0001-enable-ntsync-android16-6.12.patch"
fi

# 8. Baseband-guard (pinned commit SHA only; no floating curl | bash)
if [[ "$BBG_ENABLE" == "true" ]]; then
  echo "[+] Installing Baseband-guard pinned at commit ${BBG_COMMIT}..."
  BBG_SRC="$COMMON_DIR/../baseband-guard-src"
  rm -rf "$BBG_SRC"
  git clone --quiet "$BBG_REPO" "$BBG_SRC"
  git -C "$BBG_SRC" checkout --quiet "$BBG_COMMIT"
  rm -rf security/baseband-guard
  cp -a "$BBG_SRC" security/baseband-guard
  rm -rf security/baseband-guard/.git
  if ! grep -q 'baseband-guard' security/Makefile; then
    echo 'obj-$(CONFIG_BBG) += baseband-guard/' >> security/Makefile
  fi
  if ! grep -q 'security/baseband-guard/Kconfig' security/Kconfig; then
    if grep -q 'source "security/landlock/Kconfig"' security/Kconfig; then
      sed -i '/source "security\/landlock\/Kconfig"/a source "security/baseband-guard/Kconfig"' security/Kconfig
    else
      awk '
        { lines[NR] = $0; if ($0 ~ /^endmenu$/) last = NR }
        END {
          for (i = 1; i <= NR; i++) {
            if (i == last) print "source \"security/baseband-guard/Kconfig\""
            print lines[i]
          }
        }
      ' security/Kconfig > security/Kconfig.tmp && mv security/Kconfig.tmp security/Kconfig
    fi
  fi
  sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' security/Kconfig
  rm -rf "$BBG_SRC"
fi

# Final strict audit: fail if any .rej exists anywhere in the kernel tree
REJ_LIST="$(find . -name '*.rej' -print)"
if [[ -n "$REJ_LIST" ]]; then
  echo "[ERROR] Unexpected patch reject file(s) present:" >&2
  echo "$REJ_LIST" >&2
  exit 1
fi
find . -name '*.orig' -delete

popd >/dev/null
echo "[+] All kernel patches applied cleanly for variant: ${KERNEL_VARIANT}."
