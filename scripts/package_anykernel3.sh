#!/usr/bin/env bash
set -euo pipefail

# Layer 1 Anti-Brick Gate + Boot-only ARM64 AnyKernel3 + Raw Image Packager
# Minimal cctv18 6.12 GKI architecture (No-KSU Pure Boot + LTO_NONE/GENDWARFKSYMS ABI parity).
# Modes:
#   1) scripts/package_anykernel3.sh --check-config <out_dir>
#   2) scripts/package_anykernel3.sh <workspace_dir> <out_dir> <dist_dir>

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

KERNEL_BRANCH="${KERNEL_BRANCH:-$GKI_DEFAULT_BRANCH}"
resolve_nezha_branch_meta "$KERNEL_BRANCH"

ADIOS_ENABLE="${ADIOS_ENABLE:-false}"
ADIOS_EFFECTIVE="${ADIOS_EFFECTIVE:-false}"
RCU_LAZY_EFFECTIVE="${RCU_LAZY_EFFECTIVE:-auto}"
BBRV3_ENABLE="${BBRV3_ENABLE:-true}"
LZ4_ZSTD_ENABLE="${LZ4_ZSTD_ENABLE:-false}"

VARIANT_TITLE="HyperOS (${KMI_LABEL})"
ROOT_BANNER="No-KSU (Pure Boot)"

verify_dot_config() {
  local dot_config="$1"
  if [[ ! -f "$dot_config" ]]; then
    echo "[ERROR] .config not found: $dot_config" >&2
    exit 1
  fi

  echo "[+] Verifying .config ABI red lines & native net/EROFS/MGLRU flags (${VARIANT_TITLE} | ${ROOT_BANNER})..."

  local cfg
  for cfg in \
    CONFIG_LTO_NONE=y \
    CONFIG_MODVERSIONS=y \
    CONFIG_GENDWARFKSYMS=y \
    CONFIG_DEBUG_INFO_DWARF5=y \
    CONFIG_RFKILL=m \
    CONFIG_ZRAM=m \
    CONFIG_HZ_250=y \
    CONFIG_STACKPROTECTOR_STRONG=y \
    CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y \
    CONFIG_KASAN_HW_TAGS=y \
    CONFIG_KFENCE=y \
    CONFIG_SOFTLOCKUP_DETECTOR=y \
    CONFIG_CPU_IDLE_GOV_TEO=y \
    CONFIG_TCP_CONG_CUBIC=y \
    CONFIG_TCP_CONG_BBR=y \
    CONFIG_TCP_CONG_WESTWOOD=y \
    CONFIG_NET_SCH_FQ=y \
    CONFIG_NET_SCH_FQ_CODEL=y \
    CONFIG_NET_SCH_CAKE=y \
    CONFIG_DEFAULT_FQ=y \
    'CONFIG_DEFAULT_NET_SCH="fq"' \
    CONFIG_EROFS_FS=y \
    CONFIG_EROFS_FS_ZIP=y \
    CONFIG_LZ4_DECOMPRESS=y \
    CONFIG_LRU_GEN_ENABLED=y \
    CONFIG_UCLAMP_TASK=y \
    CONFIG_UCLAMP_TASK_GROUP=y \
    CONFIG_CGROUP_FREEZER=y \
    CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y \
    CONFIG_CRYPTO_AES_ARM64_CE_CCM=y \
    CONFIG_BLK_WBT=y \
    CONFIG_BLK_WBT_MQ=y; do
    grep -Fxq "$cfg" "$dot_config" || { echo "[ERROR] Mandatory option $cfg missing in .config!" >&2; exit 1; }
  done

  if [[ "$REQUIRE_TASK_VENDOR_PAD_1024" == "true" ]]; then
    grep -Fxq 'CONFIG_GKI_TASK_STRUCT_VENDOR_SIZE_MAX=1024' "$dot_config" || {
      echo "[ERROR] Mandatory ${KERNEL_BRANCH} GKI option CONFIG_GKI_TASK_STRUCT_VENDOR_SIZE_MAX=1024 missing in .config!" >&2
      exit 1
    }
  fi

  if grep -Fxq 'CONFIG_TRANSPARENT_HUGEPAGE=y' "$dot_config"; then
    grep -Fxq 'CONFIG_TRANSPARENT_HUGEPAGE_MADVISE=y' "$dot_config" || {
      echo "[ERROR] CONFIG_TRANSPARENT_HUGEPAGE=y is enabled but CONFIG_TRANSPARENT_HUGEPAGE_MADVISE=y is missing in .config!" >&2
      exit 1
    }
    if grep -Fxq 'CONFIG_TRANSPARENT_HUGEPAGE_ALWAYS=y' "$dot_config"; then
      echo "[ERROR] CONFIG_TRANSPARENT_HUGEPAGE_ALWAYS=y unexpectedly enabled (expected MADVISE)!" >&2
      exit 1
    fi
  else
    echo "    [INFO] CONFIG_TRANSPARENT_HUGEPAGE not enabled in .config; skipping THP_MADVISE check."
  fi

  if [[ "$RCU_LAZY_EFFECTIVE" == "true" ]] || \
     { [[ "$RCU_LAZY_EFFECTIVE" == "auto" ]] && grep -Fxq 'CONFIG_RCU_LAZY=y' "$dot_config"; }; then
    grep -Fxq 'CONFIG_RCU_LAZY=y' "$dot_config" || {
      echo "[ERROR] CONFIG_RCU_LAZY=y missing in .config when RCU_LAZY_EFFECTIVE=true!" >&2
      exit 1
    }
    grep -Fxq '# CONFIG_RCU_LAZY_DEFAULT_OFF is not set' "$dot_config" || {
      echo "[ERROR] '# CONFIG_RCU_LAZY_DEFAULT_OFF is not set' missing in .config (RCU Lazy must be default-on)!" >&2
      exit 1
    }
  elif [[ "$RCU_LAZY_EFFECTIVE" == "false" ]]; then
    if grep -Fxq 'CONFIG_RCU_LAZY=y' "$dot_config"; then
      echo "[ERROR] CONFIG_RCU_LAZY=y unexpectedly enabled when RCU_LAZY_EFFECTIVE=false (KMI protection)!" >&2
      exit 1
    fi
    echo "    [INFO] CONFIG_RCU_LAZY skipped on upstream baseline without RCU_LAZY (KMI protection)."
  else
    echo "    [INFO] CONFIG_RCU_LAZY not enabled in .config; skipping RCU_LAZY_DEFAULT_OFF check."
  fi

  if grep -Eq '(^CONFIG_EROFS_FS_PCPU_KTHREAD=|^# CONFIG_EROFS_FS_PCPU_KTHREAD is not set$)' "$dot_config"; then
    grep -Fxq 'CONFIG_EROFS_FS_PCPU_KTHREAD=y' "$dot_config" || {
      echo "[ERROR] CONFIG_EROFS_FS_PCPU_KTHREAD is supported by this branch Kconfig but not set to =y in .config!" >&2
      exit 1
    }
    if grep -Eq '(^CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI=|^# CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI is not set$)' "$dot_config"; then
      grep -Fxq 'CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI=y' "$dot_config" || {
        echo "[ERROR] CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI is supported by this branch Kconfig but not set to =y in .config!" >&2
        exit 1
      }
    fi
  else
    echo "    [INFO] CONFIG_EROFS_FS_PCPU_KTHREAD not defined in this branch Kconfig; skipping optional check."
  fi

  if [[ "$BBRV3_ENABLE" == "true" ]]; then
    grep -Fxq 'CONFIG_TCP_CONG_BBR3=y' "$dot_config" || { echo "[ERROR] CONFIG_TCP_CONG_BBR3=y missing when BBRV3_ENABLE=true!" >&2; exit 1; }
    grep -Fxq 'CONFIG_DEFAULT_BBR3=y' "$dot_config" || { echo "[ERROR] CONFIG_DEFAULT_BBR3=y missing when BBRV3_ENABLE=true!" >&2; exit 1; }
    grep -Fxq 'CONFIG_DEFAULT_TCP_CONG="bbr3"' "$dot_config" || { echo "[ERROR] CONFIG_DEFAULT_TCP_CONG=\"bbr3\" missing when BBRV3_ENABLE=true!" >&2; exit 1; }
  else
    if grep -Eq '^(CONFIG_TCP_CONG_BBR3|CONFIG_DEFAULT_BBR3)=[ym]$' "$dot_config"; then
      echo "[ERROR] CONFIG_TCP_CONG_BBR3/CONFIG_DEFAULT_BBR3 unexpectedly enabled when BBRV3_ENABLE=false!" >&2
      exit 1
    fi
    grep -Fxq 'CONFIG_DEFAULT_BBR=y' "$dot_config" || { echo "[ERROR] CONFIG_DEFAULT_BBR=y missing when BBRV3_ENABLE=false!" >&2; exit 1; }
    grep -Fxq 'CONFIG_DEFAULT_TCP_CONG="bbr"' "$dot_config" || { echo "[ERROR] CONFIG_DEFAULT_TCP_CONG=\"bbr\" missing when BBRV3_ENABLE=false!" >&2; exit 1; }
  fi

  if [[ "$ADIOS_EFFECTIVE" == "true" ]]; then
    grep -Fxq 'CONFIG_MQ_IOSCHED_ADIOS=y' "$dot_config" || { echo "[ERROR] CONFIG_MQ_IOSCHED_ADIOS=y missing when ADIOS_EFFECTIVE=true!" >&2; exit 1; }
    grep -Fxq 'CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y' "$dot_config" || { echo "[ERROR] CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y missing when ADIOS_EFFECTIVE=true!" >&2; exit 1; }
  elif grep -Eq '^CONFIG_MQ_IOSCHED_ADIOS=[ym]$' "$dot_config"; then
    echo "[ERROR] CONFIG_MQ_IOSCHED_ADIOS unexpectedly enabled when ADIOS_EFFECTIVE=false!" >&2
    exit 1
  fi

  # Subsystems forbidden as BOTH =y and =m
  local forbidden_hit
  forbidden_hit="$(grep -E '^(CONFIG_KSU|CONFIG_KSU_SUSFS|CONFIG_LTO_CLANG_THIN|CONFIG_LTO_CLANG_FULL|CONFIG_GENKSYMS|CONFIG_WQ_WATCHDOG|CONFIG_PID_IN_CONTEXTIDR|CONFIG_TRIM_UNUSED_KSYMS|CONFIG_MODULE_SIG_FORCE|CONFIG_MODULE_SIG_PROTECT|CONFIG_REKERNEL|CONFIG_REKERNEL_NETWORK|CONFIG_BBG|CONFIG_TCP_CONG_BRUTAL|CONFIG_IP_SET|CONFIG_IP6_NF_NAT|CONFIG_IP6_NF_TARGET_MASQUERADE|CONFIG_SYSVIPC)=[ym]$' "$dot_config" || true)"
  if [[ -n "$forbidden_hit" ]]; then
    echo "[ERROR] Forbidden option(s) unexpectedly enabled in .config:" >&2
    echo "$forbidden_hit" >&2
    exit 1
  fi

  echo "[+] .config verification PASSED (${VARIANT_TITLE} | ${ROOT_BANNER})."
}

if [[ "${1:-}" == "--check-config" ]]; then
  OUT_DIR="${2:?Usage: $0 --check-config <out_dir>}"
  verify_dot_config "$OUT_DIR/.config"
  exit 0
fi

WORKDIR="${1:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"
OUT_DIR="${2:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"
DIST_DIR="${3:?Usage: $0 <workspace_dir> <out_dir> <dist_dir>}"

IMAGE="$OUT_DIR/arch/arm64/boot/Image"
DOT_CONFIG="$OUT_DIR/.config"
if [[ -f "$OUT_DIR/vmlinux.symvers" ]]; then
  SYMVERS="$OUT_DIR/vmlinux.symvers"
elif [[ -f "$OUT_DIR/Module.symvers" ]]; then
  SYMVERS="$OUT_DIR/Module.symvers"
else
  SYMVERS=""
fi

if [[ ! -f "$IMAGE" ]]; then
  echo "[ERROR] Compiled kernel Image not found: $IMAGE" >&2
  exit 1
fi

echo "[+] [Layer 1 Gate] Verifying Image binary, size, .config, and KMI (${VARIANT_TITLE} | ${ROOT_BANNER})..."

IMG_FILE_INFO="$(file "$IMAGE")"
echo "    Image type: $IMG_FILE_INFO"
if ! grep -Eq 'Linux kernel ARM64 boot executable|ARM64' <<<"$IMG_FILE_INFO"; then
  echo "[ERROR] Compiled Image is not a valid ARM64 boot executable!" >&2
  exit 1
fi

IMG_SIZE_BYTES="$(stat -c '%s' "$IMAGE")"
IMG_SIZE_MB=$((IMG_SIZE_BYTES / 1024 / 1024))
echo "    Image size: ${IMG_SIZE_BYTES} bytes (${IMG_SIZE_MB} MB)"
if (( IMG_SIZE_BYTES < 15 * 1024 * 1024 || IMG_SIZE_BYTES > 80 * 1024 * 1024 )); then
  echo "[ERROR] Kernel Image size (${IMG_SIZE_MB} MB) outside safe 15-80 MB bounds!" >&2
  exit 1
fi

KERNEL_BANNER="$(strings -a "$IMAGE" | grep -m 1 '^Linux version ' || true)"
if [[ -z "$KERNEL_BANNER" ]]; then
  echo "[ERROR] Could not locate Linux version banner in $IMAGE" >&2
  exit 1
fi
KERNEL_RELEASE="$(awk '{print $3}' <<<"$KERNEL_BANNER")"
BASE_VER="${KERNEL_RELEASE%%-*}"
echo "    Banner:   $KERNEL_BANNER"
echo "    Release:  $KERNEL_RELEASE"
echo "    Base Ver: $BASE_VER"

verify_dot_config "$DOT_CONFIG"

MODULE_LAYOUT_CRC="unknown"
VENDOR_DATA_PAD_CRC="unknown"
LZ4_DECOMPRESS_CRC="unknown"
if [[ -n "$SYMVERS" && -f "$SYMVERS" ]]; then
  SYMVERS_NAME="$(basename "$SYMVERS")"
  SYM_COUNT="$(wc -l < "$SYMVERS")"
  echo "    ${SYMVERS_NAME} exported symbols: ${SYM_COUNT}"
  if (( SYM_COUNT < 1000 )); then
    echo "[ERROR] ${SYMVERS_NAME} appears truncated (${SYM_COUNT} symbols)!" >&2
    exit 1
  fi
  for kmi_sym in module_layout vendor_data_pad tcp_register_congestion_control tcp_unregister_congestion_control drm_atomic_helper_check_modeset LZ4_decompress_safe; do
    if ! awk -v sym="$kmi_sym" '$2 == sym { found=1; exit } END { exit (found ? 0 : 1) }' "$SYMVERS"; then
      echo "[ERROR] Core KMI symbol '${kmi_sym}' missing from ${SYMVERS_NAME}!" >&2
      echo "--- ${SYMVERS_NAME} head ---" >&2
      head -n 3 "$SYMVERS" >&2 || true
      echo "--- grep ${kmi_sym} ---" >&2
      grep -F "$kmi_sym" "$SYMVERS" | head -n 3 >&2 || true
      exit 1
    fi
  done
  MODULE_LAYOUT_CRC="$(awk '$2 == "module_layout" { print $1; exit }' "$SYMVERS")"
  VENDOR_DATA_PAD_CRC="$(awk '$2 == "vendor_data_pad" { print $1; exit }' "$SYMVERS")"
  LZ4_DECOMPRESS_CRC="$(awk '$2 == "LZ4_decompress_safe" { print $1; exit }' "$SYMVERS")"
  echo "    CRC module_layout:       ${MODULE_LAYOUT_CRC:-missing}"
  echo "    CRC vendor_data_pad:     ${VENDOR_DATA_PAD_CRC:-missing}"
  echo "    CRC LZ4_decompress_safe: ${LZ4_DECOMPRESS_CRC:-missing}"
  if [[ "${VENDOR_DATA_PAD_CRC,,}" == "0xa4519653" ]]; then
    echo "[ERROR] vendor_data_pad CRC is 0xa4519653 (unstable DWARF array size)! KBUILD_GENDWARFKSYMS_STABLE=1 did not take effect — stock vendor_dlkm will reject sched_walt.ko and panic at boot!" >&2
    exit 1
  fi

  EXPECTED_CRC_FILE="$REPO_ROOT/configs/kmi_expected_crc.txt"
  if [[ -f "$EXPECTED_CRC_FILE" ]]; then
    echo "    Verifying expected KMI symbol CRCs from configs/kmi_expected_crc.txt..."
    expected_checked=0
    while IFS= read -r crc_line || [[ -n "$crc_line" ]]; do
      crc_line="${crc_line%%#*}"
      crc_line="${crc_line//$'\r'/}"
      read -r col1 col2 extra <<<"$crc_line" || true
      [[ -z "${col1:-}" ]] && continue
      if [[ -z "${col2:-}" || -n "${extra:-}" ]]; then
        echo "[ERROR] Malformed line in configs/kmi_expected_crc.txt: '${crc_line}' (expected: <0xCRC> <symbol>)" >&2
        exit 1
      fi
      if [[ "$col1" =~ ^0[xX][0-9a-fA-F]+$ ]]; then
        exp_crc="$col1"
        exp_sym="$col2"
      elif [[ "$col2" =~ ^0[xX][0-9a-fA-F]+$ ]]; then
        exp_sym="$col1"
        exp_crc="$col2"
      else
        echo "[ERROR] Invalid CRC format in configs/kmi_expected_crc.txt line '${crc_line}' (expected: <0xCRC> <symbol>)!" >&2
        exit 1
      fi
      actual_crc="$(awk -v sym="$exp_sym" '$2 == sym { print $1; exit }' "$SYMVERS")"
      if [[ -z "$actual_crc" ]]; then
        echo "[ERROR] Expected KMI symbol '${exp_sym}' missing from ${SYMVERS_NAME}!" >&2
        exit 1
      fi
      if [[ "${actual_crc,,}" != "${exp_crc,,}" ]]; then
        echo "[ERROR] KMI CRC mismatch for '${exp_sym}': expected ${exp_crc}, got ${actual_crc} in ${SYMVERS_NAME}!" >&2
        exit 1
      fi
      expected_checked=$((expected_checked + 1))
    done < "$EXPECTED_CRC_FILE"
    echo "    Expected KMI CRC check PASSED (${expected_checked} symbol(s))."
  else
    echo "    [INFO] Optional configs/kmi_expected_crc.txt not found; skipping pinned CRC comparison."
  fi
else
  echo "[ERROR] Neither vmlinux.symvers nor Module.symvers was generated in $OUT_DIR!" >&2
  exit 1
fi

echo "[+] [Layer 1 Gate] PASSED (${VARIANT_TITLE} | ${ROOT_BANNER})."

# Fetch pinned AnyKernel3
AK3_DIR="$WORKDIR/AnyKernel3"
rm -rf "$AK3_DIR"
git clone "$ANYKERNEL3_REPO" "$AK3_DIR"
git -C "$AK3_DIR" checkout --quiet "$ANYKERNEL3_REF"
rm -rf "$AK3_DIR/.git" "$AK3_DIR/.github" "$AK3_DIR/README.md"
rm -f "$AK3_DIR"/Image* "$AK3_DIR"/zImage* "$AK3_DIR"/dtb "$AK3_DIR"/*.img

# Extract & verify ARM64-v8a busybox/magiskboot/magiskpolicy via shared helper
ensure_magisk_arm64_tools "$WORKDIR" all
cp -f "$MAGISK_TOOLS_DIR/lib/arm64-v8a/libbusybox.so" "$AK3_DIR/tools/busybox"
cp -f "$MAGISK_TOOLS_DIR/lib/arm64-v8a/libmagiskboot.so" "$AK3_DIR/tools/magiskboot"
cp -f "$MAGISK_TOOLS_DIR/lib/arm64-v8a/libmagiskpolicy.so" "$AK3_DIR/tools/magiskpolicy"
chmod 755 "$AK3_DIR/tools/busybox" "$AK3_DIR/tools/magiskboot" "$AK3_DIR/tools/magiskpolicy" "$AK3_DIR/META-INF/com/google/android/update-binary"

# Stamp strictly boot-only anykernel.sh (NEVER touches init_boot or bundles modules)
cp -f "$IMAGE" "$AK3_DIR/Image"
sed \
  -e "s|__VARIANT_TITLE__|${VARIANT_TITLE}|g" \
  -e "s|__ROOT_BANNER__|${ROOT_BANNER}|g" \
  "$REPO_ROOT/anykernel3/anykernel.sh" > "$AK3_DIR/anykernel.sh"

# Write KMI generation tag for AnyKernel3 pre-flash guard (android16-6 / android16-5)
printf '%s\n' "$KMI_GEN" > "$AK3_DIR/kmi_gen.txt"

BUILD_TIME="$(TZ='Asia/Taipei' date +'%Y-%m-%d %H:%M:%S %Z')"
QEMU_ALGO_SUMMARY="cubic/bbr/westwood (default=bbr)"
BBR_DEFAULT_SUMMARY="bbr (default), cubic, westwood"
[[ "$BBRV3_ENABLE" == "true" ]] && {
  QEMU_ALGO_SUMMARY="cubic/bbr/bbr3/westwood (default=bbr3, bbr3<->bbr sysctl & bbr3_beta rw verified)"
  BBR_DEFAULT_SUMMARY="bbr3 (default), bbr, cubic, westwood"
}
[[ "$ADIOS_EFFECTIVE" == "true" ]] && QEMU_ALGO_SUMMARY="${QEMU_ALGO_SUMMARY} + adios registered"

LZ4_ZSTD_DESC="${LZ4_ZSTD_ENABLE}"
[[ "$LZ4_ZSTD_ENABLE" == "true" ]] && LZ4_ZSTD_DESC="true (EXPERIMENTAL — alters LZ4/ZSTD DWARF CRCs)"

cat > "$AK3_DIR/BUILD_INFO.txt" <<EOF
Device: ${DEVICE_MODEL} (${DEVICE_CODENAME}) / ${SOC_PLATFORM}
Edition: ${VARIANT_TITLE} (${KMI_LABEL})
Source Tree: ${GKI_COMMON_REPO} (${KERNEL_BRANCH})
UPSTREAM_SHA=${UPSTREAM_SHA:-unknown}
Kernel Release: ${KERNEL_RELEASE}
Kernel Banner: ${KERNEL_BANNER}
Root Mode: No-KSU (Pure Boot — preserves init_boot LKM / Magisk / APatch Root)
ABI & Security Gates:
  - KMI Parity: LTO=none + GENDWARFKSYMS (--stable) + DWARF5 + Modversions (RFKILL=m, ZRAM=m)
  - KMI Symbol CRCs: module_layout=${MODULE_LAYOUT_CRC:-unknown}, vendor_data_pad=${VENDOR_DATA_PAD_CRC:-unknown}, LZ4_decompress_safe=${LZ4_DECOMPRESS_CRC:-unknown}
  - EROFS & Security: EROFS_FS=y, EROFS_FS_ZIP=y, LZ4_DECOMPRESS=y, HZ_250=y, StackProtector Strong + KASAN HW Tags + KFENCE
  - QEMU ARM64 Boot Smoke Test: verified (NEZHA_QEMU_BOOT_OK + MGLRU + RCU_LAZY + ${QEMU_ALGO_SUMMARY})
  - AnyKernel3 Strictly Boot-Only (nezha locked, KMI gen guard, 1M-block pre-flash boot backup + boot_known_good.img, never touches init_boot): enabled
Feature Flags:
  - Built-in KernelSU: false (No-KSU)
  - KMI-Safe BBRv3 (tcp_bbr3): ${BBRV3_ENABLE} (zero struct ABI changes, runtime params in /sys/module/tcp_bbr3/parameters/, algo='bbr3')
  - Native Network + Memory: ${BBR_DEFAULT_SUMMARY} + fq (default), fq_codel, cake + MGLRU (default-on) + WQ_POWER_EFFICIENT_DEFAULT
  - Taiwan CHT 4G/5G TCP Defaults: tcp_mtu_probing=1, tcp_slow_start_after_idle=0, tcp_keepalive=240/30/4, tcp_ecn=2, tcp_fastopen=3
  - High-BDP 5G / Wi-Fi 6E/7 Buffers: rmem_max/tcp_rmem_max=16MB (def 256KB), wmem_max/tcp_wmem_max=8MB (def 64KB), netdev_max_backlog=4096, netdev_budget=600
  - KMI-Safe Tuning: CC_OPTIMIZE_FOR_PERFORMANCE (-O2), CPU_IDLE_GOV_TEO, CRYPTO_AES_ARM64_CE_CCM=y, BLK_WBT_MQ=y, WQ_WATCHDOG=n, PID_IN_CONTEXTIDR=n, RCU_LAZY=${RCU_LAZY_EFFECTIVE}
  - ADIOS I/O Scheduler: ${ADIOS_EFFECTIVE} (requested=${ADIOS_ENABLE})
  - LZ4 / ZSTD Patches: ${LZ4_ZSTD_DESC}
  - Userspace Control: Pure Kernel — controlled by NezhaControl ROM
Build Time: ${BUILD_TIME}
EOF

mkdir -p "$DIST_DIR"
ZIP_NAME="AnyKernel3-Xiaomi17Ultra-nezha-${KMI_LABEL}-${KERNEL_RELEASE}-NoKSU.zip"
[[ "$LZ4_ZSTD_ENABLE" == "true" ]] && ZIP_NAME="AnyKernel3-Xiaomi17Ultra-nezha-${KMI_LABEL}-${KERNEL_RELEASE}-NoKSU-EXP.zip"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"

pushd "$AK3_DIR" >/dev/null
zip -r9 -q "$ZIP_PATH" . \
  -x './.git/*' './README.md' './*placeholder' './ramdisk/placeholder' './patch/placeholder'
zip -z "$ZIP_PATH" < BUILD_INFO.txt >/dev/null
popd >/dev/null

unzip -t "$ZIP_PATH" >/dev/null
ZIP_LIST="$(unzip -l "$ZIP_PATH")"
for req in 'META-INF/com/google/android/update-binary' 'tools/ak3-core.sh' 'tools/busybox' 'tools/magiskboot' 'tools/magiskpolicy' 'anykernel.sh' 'kmi_gen.txt' 'Image'; do
  grep -Fq "$req" <<<"$ZIP_LIST" || { echo "[ERROR] Zip missing $req" >&2; exit 1; }
done

cp -f "$IMAGE" "$DIST_DIR/Image"
cp -f "$DOT_CONFIG" "$DIST_DIR/kernel.config"
cp -f "$AK3_DIR/BUILD_INFO.txt" "$DIST_DIR/BUILD_INFO.txt"

cat > "$DIST_DIR/META.env" <<EOF
KMI_LABEL=${KMI_LABEL}
BASE_VER=${BASE_VER}
KERNEL_RELEASE=${KERNEL_RELEASE}
UPSTREAM_SHA=${UPSTREAM_SHA:-unknown}
ZIP_NAME=${ZIP_NAME}
BBRV3_ENABLE=${BBRV3_ENABLE}
ADIOS_EFFECTIVE=${ADIOS_EFFECTIVE}
LZ4_ZSTD_ENABLE=${LZ4_ZSTD_ENABLE}
EOF

pushd "$DIST_DIR" >/dev/null
sha256sum "$ZIP_NAME" "Image" "BUILD_INFO.txt" > "SHA256SUMS"
popd >/dev/null

echo "[+] Packaged AnyKernel3 zip, raw Image, META.env & SHA256SUMS: $DIST_DIR"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS"
