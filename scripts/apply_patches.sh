#!/usr/bin/env bash
set -euo pipefail

# Strict zero-fuzz (-F 0) patch applier for Xiaomi 17 Ultra (nezha / SM8850) cctv18 6.12 GKI:
#   1) Mandatory SM8850 DRM clone validation bypass (6.12.69+)
#   2) Legacy 6.12.23 DMV debug vendor hooks (when absent upstream)
#   3) KMI-Safe Taiwan CHT 4G/5G TCP sysctl boot defaults (static tcp_sk_init() only)
#   4) KMI-Safe 5G/Wi-Fi 6E/7 high-BDP TCP/UDP buffer ceilings & RX backlog
#   5) Optional KMI-Safe BBRv3 (tcp_bbr3.c + Kconfig/Makefile; zero core struct edits)
#   6) Optional Experimental cctv18 6.12 LZ4 1.10.0 + ZSTD 1.5.7 patches

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
BBRV3_ENABLE="${BBRV3_ENABLE:-true}"
LZ4_ZSTD_ENABLE="${LZ4_ZSTD_ENABLE:-false}"

for flag_name in BBRV3_ENABLE LZ4_ZSTD_ENABLE; do
  flag_val="${!flag_name}"
  if [[ "$flag_val" != "true" && "$flag_val" != "false" ]]; then
    echo "[ERROR] Invalid ${flag_name}='${flag_val}' (expected 'true' or 'false')." >&2
    exit 1
  fi
done

echo "[+] Minimal Patch Flags: BBRV3=${BBRV3_ENABLE}, LZ4_ZSTD_EXP=${LZ4_ZSTD_ENABLE}"

apply_strict_patch() {
  local label="$1"
  local patch_file="$2"
  echo "[+] Checking patch: ${label} ($(basename "$patch_file"))..."

  if patch -p1 -R --dry-run -s -f < "$patch_file" >/dev/null 2>&1; then
    echo "    -> Already applied upstream/locally (reverse dry-run succeeded), skipping."
    return 0
  fi

  if ! patch -p1 --dry-run -N -F 0 < "$patch_file"; then
    echo "[ERROR] Patch conflict detected for: ${label} (${patch_file})" >&2
    exit 1
  fi

  patch -p1 -N -F 0 --no-backup-if-mismatch -r - < "$patch_file"
}

pushd "$COMMON_DIR" >/dev/null

# 1. Mandatory Xiaomi SM8850 DRM clone validation bypass (KMI-neutral static function fix; 6.12.69+)
if grep -q 'bypassing clone validation for crtc' drivers/gpu/drm/drm_atomic_helper.c; then
  echo "[+] Xiaomi SM8850 DRM clone validation bypass already present, skipping."
elif ! grep -q 'drm_atomic_check_valid_clones' drivers/gpu/drm/drm_atomic_helper.c; then
  echo "[+] drm_atomic_check_valid_clones() absent in this branch (e.g. 6.12.23), skipping."
else
  apply_strict_patch "Xiaomi SM8850 DRM clone validation bypass" \
    "$REPO_ROOT/patches/xiaomi-sm8850/0001-drm-bypass-clone-validation.patch"
fi

# 2. Legacy 6.12.23 (2025-06) DMV debug vendor hooks check (already upstream on 6.12.69+)
if [[ ! -f include/trace/hooks/dmv_debug.h ]]; then
  echo "[+] Installing legacy SM8850 DMV debug vendor hooks..."
  cp "$REPO_ROOT/patches/xiaomi-sm8850/dmv_debug.h" include/trace/hooks/dmv_debug.h
  if ! grep -q '<trace/hooks/dmv_debug.h>' drivers/android/vendor_hooks.c; then
    if ! grep -q '^#include <trace/hooks/usb\.h>' drivers/android/vendor_hooks.c; then
      echo "[ERROR] Anchor '#include <trace/hooks/usb.h>' not found in drivers/android/vendor_hooks.c!" >&2
      exit 1
    fi
    sed -i '/^#include <trace\/hooks\/usb\.h>/a #include <trace\/hooks\/dmv_debug.h>' drivers/android/vendor_hooks.c
    if ! grep -q '<trace/hooks/dmv_debug.h>' drivers/android/vendor_hooks.c; then
      echo "[ERROR] Failed to insert '#include <trace/hooks/dmv_debug.h>' into drivers/android/vendor_hooks.c!" >&2
      exit 1
    fi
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

# 3. KMI-Safe Taiwan CHT 4G/5G TCP sysctl boot defaults (static tcp_sk_init() only; zero ABI edits)
apply_strict_patch "Taiwan CHT 4G/5G TCP sysctl boot defaults" \
  "$REPO_ROOT/patches/net/0002-tcp-cht-tw-mobile-defaults.patch"

# 4. KMI-Safe 5G/Wi-Fi 6E/7 high-BDP TCP/UDP buffer ceilings & RX backlog (zero ABI edits)
apply_strict_patch "5G/Wi-Fi 6E/7 high-BDP TCP/UDP buffers & RX backlog" \
  "$REPO_ROOT/patches/net/0003-net-high-bdp-wifi-5g-buffers.patch"

# 5. Optional KMI-Safe BBRv3 (net/ipv4/tcp_bbr3.c + Kconfig/Makefile only; zero ABI edits)
if [[ "$BBRV3_ENABLE" == "true" ]]; then
  echo "[+] Installing KMI-Safe BBRv3 (net/ipv4/tcp_bbr3.c)..."
  cp -f "$REPO_ROOT/patches/net/tcp_bbr3.c" net/ipv4/tcp_bbr3.c
  apply_strict_patch "KMI-Safe BBRv3 Kconfig/Makefile registration" \
    "$REPO_ROOT/patches/net/0001-tcp-bbrv3-kconfig-makefile.patch"
else
  echo "[+] KMI-Safe BBRv3 disabled (minimal boot-safe mode)."
fi

# 6. Optional Experimental cctv18 6.12 LZ4 1.10.0 (ARMv8 ASM) + ZSTD 1.5.7 patches
if [[ "$LZ4_ZSTD_ENABLE" == "true" ]]; then
  echo "[WARN] Experimental LZ4/ZSTD patchset enabled: modifies include/linux/lz4.h & zstd_lib.h (alters LZ4_*/zstd_* DWARF CRCs)."
  apply_strict_patch "LZ4 1.10.0 + ARMv8 ASM upgrade (experimental)" "$REPO_ROOT/patches/zram/001-lz4.patch"
  apply_strict_patch "ZSTD 1.5.7 upgrade (experimental)" "$REPO_ROOT/patches/zram/002-zstd.patch"
else
  echo "[+] Experimental LZ4/ZSTD patches disabled (KMI-strict mode)."
fi

# Final defense-in-depth audit: fail if any .rej exists anywhere in the kernel tree
REJ_LIST="$(find . -name '*.rej' -print -quit)"
if [[ -n "$REJ_LIST" ]]; then
  echo "[ERROR] Unexpected patch reject file(s) present: ${REJ_LIST}" >&2
  exit 1
fi

popd >/dev/null
echo "[+] Minimal patches applied cleanly."
