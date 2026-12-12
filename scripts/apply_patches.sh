#!/usr/bin/env bash
set -euo pipefail

# Apply Xiaomi SM8850 (nezha / popsicle-w-oss), ZRAM (LZ4/ZSTD), VINTF,
# CVE security, Baseband-guard, and variant-specific (HyperOS / AOSP) patches.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
KERNEL_VARIANT="${KERNEL_VARIANT:-hyperos}"
LZ4_ZSTD_ENABLE="${LZ4_ZSTD_ENABLE:-true}"
BETTER_NET="${BETTER_NET:-true}"
BBG_ENABLE="${BBG_ENABLE:-true}"

apply_optional_patch() {
  local label="$1"
  local patch_file="$2"
  echo "[+] Applying ${label}..."
  if patch -p1 --dry-run -N -F 3 < "$patch_file" >/dev/null 2>&1; then
    patch -p1 -N -F 3 < "$patch_file"
  else
    echo "    [WARN] ${label} had partial/already-applied hunks; applying with --forward..."
    patch -p1 -N -F 3 < "$patch_file" || true
  fi
}

pushd "$COMMON_DIR" >/dev/null

# 1. Xiaomi SM8850 DRM clone validation bypass (mandatory for both HyperOS & AOSP vendor_dlkm)
echo "[+] Applying Xiaomi SM8850 DRM clone validation bypass patch..."
if ! grep -q 'bypassing clone validation for crtc' drivers/gpu/drm/drm_atomic_helper.c; then
  patch -p1 -N -F 3 < "$REPO_ROOT/patches/xiaomi-sm8850/0001-drm-bypass-clone-validation.patch"
else
  echo "    -> Already applied, skipping."
fi

# 2. Xiaomi SM8850 DMV debug vendor hooks (required on 6.12.23; already upstream in 6.12.69)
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

# 3. LZ4 1.10.0 + ZSTD 1.5.7 performance upgrade patches
if [[ "$LZ4_ZSTD_ENABLE" == "true" ]]; then
  apply_optional_patch "LZ4 1.10.0 upgrade" "$REPO_ROOT/patches/zram/001-lz4.patch"
  apply_optional_patch "ZSTD 1.5.7 upgrade" "$REPO_ROOT/patches/zram/002-zstd.patch"
fi

# 4. VINTF CONFIG_IP6_NF_NAT hide patch (prevents Android boot warning dialog on HyperOS & AOSP)
if [[ "$BETTER_NET" == "true" ]]; then
  apply_optional_patch "VINTF config_data IPv6 NAT hide" "$REPO_ROOT/patches/common/0001-hide-ip6-nf-nat-vintf.patch"
fi

# 5. CVE-2026-43499 rtmutex security fix (skip cleanly if already upstream)
echo "[+] Checking CVE-2026-43499 rtmutex fix..."
if ! grep -q 'struct task_struct \*waiter_task = waiter->task;' kernel/locking/rtmutex.c; then
  apply_optional_patch "CVE-2026-43499 rtmutex fix" "$REPO_ROOT/patches/common/0002-cve-2026-43499-rtmutex-6.12.patch"
else
  echo "    -> Already present upstream, skipping."
fi

# 6. AOSP / Custom ROM specific patches (NTSync unlock for Winlator/Proton)
if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
  apply_optional_patch "AOSP NTSync (/dev/ntsync) unlock" "$REPO_ROOT/patches/aosp/0001-enable-ntsync-android16-6.12.patch"
fi

# 7. Baseband-guard kernel-level partition protection
if [[ "$BBG_ENABLE" == "true" ]]; then
  echo "[+] Installing Baseband-guard..."
  curl -sSL "$BBG_SETUP_URL" | bash
  sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' security/Kconfig
fi

# Report and clean any .rej / .orig files so tree stays auditable
REJ_COUNT="$(find . -name '*.rej' | wc -l)"
if (( REJ_COUNT > 0 )); then
  echo "[WARN] Found $REJ_COUNT patch reject file(s):"
  find . -name '*.rej'
  find . -name '*.rej' -delete
fi
find . -name '*.orig' -delete

popd >/dev/null
echo "[+] All kernel patches applied for variant: ${KERNEL_VARIANT}."
