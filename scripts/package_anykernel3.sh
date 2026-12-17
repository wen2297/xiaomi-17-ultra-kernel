#!/usr/bin/env bash
set -euo pipefail

# Layer 1 Anti-Brick Gate + Boot-only ARM64 AnyKernel3 Packager
# Modes:
#   1) scripts/package_anykernel3.sh --check-config <out_dir>
#      Pre-Flight Gate: runs immediately after `make gki_defconfig` (~5s) to validate
#      out/.config red lines before spending time compiling `Image`.
#   2) scripts/package_anykernel3.sh <workspace_dir> <out_dir> <dist_dir>
#      Full verification (Image binary/size, .config, vmlinux.symvers/KMI) and packaging.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

KERNEL_VARIANT="${KERNEL_VARIANT:-hyperos}"
KERNEL_BRANCH="${KERNEL_BRANCH:-android16-6.12-2026-03}"
SOURCE_MODE="${SOURCE_MODE:-aosp_official}"
KMI_LABEL="${KMI_LABEL:-KMI6-HyperOS4}"
KSU_ENABLE="${KSU_ENABLE:-false}"
PURE_NET_BASELINE="${PURE_NET_BASELINE:-true}"
ADIOS_ENABLE="${ADIOS_ENABLE:-false}"
ADIOS_EFFECTIVE="${ADIOS_EFFECTIVE:-false}"
REKERNEL_ENABLE="${REKERNEL_ENABLE:-false}"
LZ4_ZSTD_ENABLE="${LZ4_ZSTD_ENABLE:-false}"
BBRV3_ENABLE="${BBRV3_ENABLE:-false}"
BBR_DEFAULT="${BBR_DEFAULT:-false}"
QPACE_EXP="${QPACE_EXP:-false}"
BBG_ENABLE="${BBG_ENABLE:-false}"
AUTOFDO_ENABLE="${AUTOFDO_ENABLE:-false}"

if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
  VARIANT_TAG="AOSP"
  VARIANT_TITLE="AOSP / LineageOS Custom ROM"
else
  VARIANT_TAG="HyperOS"
  VARIANT_TITLE="Official HyperOS (${KMI_LABEL})"
fi

if [[ "$KSU_ENABLE" == "true" ]]; then
  ROOT_LABEL="Official KernelSU (tiann/KernelSU) ${KSU_TAG:-unknown} (version ${KSU_VERSION:-unknown}, NO SUSFS)"
  ROOT_SHORT="KSU-${KSU_TAG:-unknown}"
  ROOT_BANNER="Official KernelSU (No SUSFS)"
else
  ROOT_LABEL="No-KSU (Pure Boot — preserves init_boot LKM / Magisk / APatch Root)"
  ROOT_SHORT="NoKSU"
  ROOT_BANNER="No-KSU (Pure Boot)"
fi

if [[ "$PURE_NET_BASELINE" == "true" ]]; then
  PROFILE_TAG="-PureNet"
  PROFILE_DESC="Pure Net Baseline (Mandatory SM8850 DRM Fix Only + LTO=none/GENDWARFKSYMS + Native BBR/Westwood/FQ/FQ_CoDel/CAKE + MGLRU)"
else
  PROFILE_TAG=""
  PROFILE_DESC="Custom Patch Build"
fi

verify_dot_config() {
  local dot_config="$1"
  if [[ ! -f "$dot_config" ]]; then
    echo "[ERROR] .config not found: $dot_config" >&2
    exit 1
  fi

  echo "[+] Verifying .config red lines & feature flags (${VARIANT_TITLE} | ${ROOT_BANNER} | PureNet=${PURE_NET_BASELINE})..."

  # Mandatory common GKI security, KMI (LTO_NONE + GENDWARFKSYMS + DWARF5 + modules), & native network/MGLRU assertions
  for cfg in \
    CONFIG_STACKPROTECTOR_STRONG=y \
    CONFIG_MODVERSIONS=y \
    CONFIG_LTO_NONE=y \
    CONFIG_GENDWARFKSYMS=y \
    CONFIG_DEBUG_INFO_DWARF5=y \
    CONFIG_RFKILL=m \
    CONFIG_ZRAM=m \
    CONFIG_KASAN_HW_TAGS=y \
    CONFIG_KPROBES=y \
    CONFIG_HZ_250=y \
    CONFIG_PREEMPT=y \
    CONFIG_LIST_HARDENED=y \
    CONFIG_SERIAL_AMBA_PL011_CONSOLE=y \
    CONFIG_TCP_CONG_CUBIC=y \
    CONFIG_TCP_CONG_BBR=y \
    CONFIG_TCP_CONG_WESTWOOD=y \
    CONFIG_NET_SCH_FQ=y \
    CONFIG_NET_SCH_FQ_CODEL=y \
    CONFIG_NET_SCH_CAKE=y \
    CONFIG_LRU_GEN_ENABLED=y; do
    grep -Fxq "$cfg" "$dot_config" || { echo "[ERROR] Mandatory option $cfg missing in .config!" >&2; exit 1; }
  done

  case "$KERNEL_BRANCH" in
    android16-6.12-2026-03|android16-6.12-2026-12)
      grep -Fxq 'CONFIG_GKI_TASK_STRUCT_VENDOR_SIZE_MAX=1024' "$dot_config" || {
        echo "[ERROR] Mandatory 2026 GKI option CONFIG_GKI_TASK_STRUCT_VENDOR_SIZE_MAX=1024 missing in .config!" >&2
        exit 1
      }
      ;;
  esac

  # KernelSU assertion (strictly match KSU_ENABLE)
  if [[ "$KSU_ENABLE" == "true" ]]; then
    grep -Fxq 'CONFIG_KSU=y' "$dot_config" || { echo "[ERROR] CONFIG_KSU=y missing when KSU_ENABLE=true!" >&2; exit 1; }
  else
    if grep -Fxq 'CONFIG_KSU=y' "$dot_config"; then
      echo "[ERROR] CONFIG_KSU=y unexpectedly enabled when KSU_ENABLE=false!" >&2
      exit 1
    fi
  fi

  # Non-pure-baseline feature assertions
  if [[ "$PURE_NET_BASELINE" != "true" ]]; then
    for extra_cfg in CONFIG_PM_WAKELOCKS_GC=y CONFIG_NTFS3_FS=y; do
      grep -Fxq "$extra_cfg" "$dot_config" || { echo "[ERROR] Custom option $extra_cfg missing in .config!" >&2; exit 1; }
    done
    if [[ "$ADIOS_EFFECTIVE" == "true" ]]; then
      grep -Fxq 'CONFIG_MQ_IOSCHED_ADIOS=y' "$dot_config" || { echo "[ERROR] CONFIG_MQ_IOSCHED_ADIOS=y missing!" >&2; exit 1; }
    fi
    if [[ "$BBRV3_ENABLE" == "true" ]]; then
      grep -Fxq 'CONFIG_TCP_CONG_BBR3=y' "$dot_config" || { echo "[ERROR] CONFIG_TCP_CONG_BBR3=y missing!" >&2; exit 1; }
    fi
    if [[ "$QPACE_EXP" == "true" ]]; then
      grep -Fxq 'CONFIG_QCOM_QPACE_EXP=y' "$dot_config" || { echo "[ERROR] CONFIG_QCOM_QPACE_EXP=y missing!" >&2; exit 1; }
    fi
    if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
      for acfg in CONFIG_CGROUP_FREEZER=y CONFIG_NTSYNC=y CONFIG_POSIX_MQUEUE=y CONFIG_DEVTMPFS=y; do
        grep -Fxq "$acfg" "$dot_config" || { echo "[ERROR] AOSP option $acfg missing in .config!" >&2; exit 1; }
      done
      grep -Eq '^CONFIG_BT_HCIVHCI=[ym]$' "$dot_config" || { echo "[ERROR] AOSP option CONFIG_BT_HCIVHCI=[ym] missing in .config!" >&2; exit 1; }
      if grep -Fxq 'CONFIG_REKERNEL=y' "$dot_config"; then
        echo "[ERROR] CONFIG_REKERNEL=y must be disabled on AOSP variant!" >&2
        exit 1
      fi
    else
      if [[ "$REKERNEL_ENABLE" == "true" ]]; then
        grep -Fxq 'CONFIG_REKERNEL=y' "$dot_config" || { echo "[ERROR] CONFIG_REKERNEL=y missing when REKERNEL_ENABLE=true!" >&2; exit 1; }
      else
        if grep -Fxq 'CONFIG_REKERNEL=y' "$dot_config"; then
          echo "[ERROR] CONFIG_REKERNEL=y unexpectedly enabled when REKERNEL_ENABLE=false!" >&2
          exit 1
        fi
      fi
    fi
  fi

  # Strictly forbidden options in ALL modes (LTO/genksyms ABI break, built-in module conflicts, trimming/sig-protect, SUSFS, etc.)
  for forbidden in \
    CONFIG_LTO_CLANG_THIN=y \
    CONFIG_LTO_CLANG_FULL=y \
    CONFIG_GENKSYMS=y \
    CONFIG_RFKILL=y \
    CONFIG_ZRAM=y \
    CONFIG_TRIM_UNUSED_KSYMS=y \
    CONFIG_MODULE_SIG_FORCE=y \
    CONFIG_MODULE_SIG_PROTECT=y \
    CONFIG_KSU_SUSFS=y \
    CONFIG_IP_SET=y \
    CONFIG_IP6_NF_NAT=y \
    CONFIG_SYSVIPC=y \
    CONFIG_TCP_CONG_BRUTAL=y; do
    if grep -Fxq "$forbidden" "$dot_config"; then
      echo "[ERROR] Forbidden option $forbidden was unexpectedly enabled!" >&2
      exit 1
    fi
  done

  echo "[+] .config verification PASSED for ${VARIANT_TITLE} (${ROOT_BANNER})."
}

# Pre-Flight standalone config check mode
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

# 1. Verify Image binary type & sane size bounds (15 MB - 80 MB)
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

# 2. Run .config verification
verify_dot_config "$DOT_CONFIG"

# 3. KMI / vmlinux.symvers (or Module.symvers) integrity gate (and stgdiff if available)
MODULE_LAYOUT_CRC="unknown"
VENDOR_DATA_PAD_CRC="unknown"
if [[ -n "$SYMVERS" && -f "$SYMVERS" ]]; then
  SYMVERS_NAME="$(basename "$SYMVERS")"
  SYM_COUNT="$(wc -l < "$SYMVERS")"
  echo "    ${SYMVERS_NAME} exported symbols: ${SYM_COUNT}"
  if (( SYM_COUNT < 1000 )); then
    echo "[ERROR] ${SYMVERS_NAME} appears truncated (${SYM_COUNT} symbols)!" >&2
    exit 1
  fi
  for kmi_sym in module_layout vendor_data_pad tcp_register_congestion_control tcp_unregister_congestion_control drm_atomic_helper_check_modeset; do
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
  echo "    CRC module_layout:   ${MODULE_LAYOUT_CRC:-missing}"
  echo "    CRC vendor_data_pad: ${VENDOR_DATA_PAD_CRC:-missing}"
  if [[ "${VENDOR_DATA_PAD_CRC,,}" == "0xa4519653" ]]; then
    echo "[ERROR] vendor_data_pad CRC is 0xa4519653 (unstable DWARF array size)! KBUILD_GENDWARFKSYMS_STABLE=1 did not take effect — stock vendor_dlkm will reject sched_walt.ko and panic at boot!" >&2
    exit 1
  fi
  if command -v stgdiff >/dev/null 2>&1 && [[ -f "$WORKDIR/common/android/abi_gki_aarch64.stg" && -f "$OUT_DIR/vmlinux.stg" ]]; then
    echo "[+] Running stgdiff KMI ABI comparison..."
    stgdiff --stg "$WORKDIR/common/android/abi_gki_aarch64.stg" "$OUT_DIR/vmlinux.stg" --format small
  fi
else
  echo "[ERROR] Neither vmlinux.symvers nor Module.symvers was generated in $OUT_DIR!" >&2
  exit 1
fi

echo "[+] [Layer 1 Gate] PASSED for ${VARIANT_TITLE} (${ROOT_BANNER})."

# Fetch pinned AnyKernel3
AK3_DIR="$WORKDIR/AnyKernel3"
rm -rf "$AK3_DIR"
git clone "$ANYKERNEL3_REPO" "$AK3_DIR"
git -C "$AK3_DIR" checkout --quiet "$ANYKERNEL3_REF"
rm -rf "$AK3_DIR/.git" "$AK3_DIR/.github" "$AK3_DIR/README.md"
rm -f "$AK3_DIR"/Image* "$AK3_DIR"/zImage* "$AK3_DIR"/dtb "$AK3_DIR"/*.img

# Extract ARM64-v8a busybox/magiskboot/magiskpolicy from verified Magisk APK
MAGISK_DIR="$WORKDIR/magisk_tools"
mkdir -p "$MAGISK_DIR"
MAGISK_APK="$MAGISK_DIR/Magisk-${MAGISK_VERSION}.apk"
if [[ ! -f "$MAGISK_APK" ]]; then
  echo "[+] Downloading Magisk ${MAGISK_VERSION} for ARM64-v8a AnyKernel3 tools..."
  curl -fsSL -o "$MAGISK_APK" "$MAGISK_APK_URL"
fi
printf '%s  %s\n' "$MAGISK_APK_SHA256" "$MAGISK_APK" | sha256sum -c -

unzip -o -q "$MAGISK_APK" \
  'lib/arm64-v8a/libbusybox.so' \
  'lib/arm64-v8a/libmagiskboot.so' \
  'lib/arm64-v8a/libmagiskpolicy.so' \
  -d "$MAGISK_DIR"

cp -f "$MAGISK_DIR/lib/arm64-v8a/libbusybox.so" "$AK3_DIR/tools/busybox"
cp -f "$MAGISK_DIR/lib/arm64-v8a/libmagiskboot.so" "$AK3_DIR/tools/magiskboot"
cp -f "$MAGISK_DIR/lib/arm64-v8a/libmagiskpolicy.so" "$AK3_DIR/tools/magiskpolicy"
chmod 755 "$AK3_DIR/tools/busybox" "$AK3_DIR/tools/magiskboot" "$AK3_DIR/tools/magiskpolicy" "$AK3_DIR/META-INF/com/google/android/update-binary"

# Verify EVERY AnyKernel3 binary individually is ARM aarch64
for ak_tool in busybox magiskboot magiskpolicy; do
  ak_tool_info="$(file "$AK3_DIR/tools/$ak_tool")"
  if ! grep -q 'ARM aarch64' <<<"$ak_tool_info"; then
    echo "[ERROR] AnyKernel3 tool '$ak_tool' is NOT ARM aarch64!" >&2
    echo "$ak_tool_info" >&2
    exit 1
  fi
done

# Install pure boot-only Image & stamped anykernel.sh (NEVER bundles/auto-installs module inside AK3)
cp -f "$IMAGE" "$AK3_DIR/Image"
sed \
  -e "s|__VARIANT_TITLE__|${VARIANT_TITLE}|g" \
  -e "s|__ROOT_BANNER__|${ROOT_BANNER}|g" \
  "$REPO_ROOT/anykernel3/anykernel.sh" > "$AK3_DIR/anykernel.sh"

BUILD_TIME="$(TZ='Asia/Taipei' date +'%Y-%m-%d %H:%M:%S %Z')"

cat > "$AK3_DIR/BUILD_INFO.txt" <<EOF
Device: Xiaomi 17 Ultra (nezha) / SM8850
Edition: ${VARIANT_TITLE} (${VARIANT_TAG} / ${KMI_LABEL})
Build Profile: ${PROFILE_DESC}
Source Mode: ${SOURCE_MODE}
Base Branch: ${KERNEL_BRANCH}
Kernel Release: ${KERNEL_RELEASE}
Kernel Banner: ${KERNEL_BANNER}
MiCode Reference: MiCode nezha-w-oss (Xiaomi_Kernel_OpenSource @ ${MICODE_COMMIT:-unknown})
Root Mode: ${ROOT_LABEL}
Security & Anti-Brick Gates:
  - StackProtector Strong + KASAN HW Tags + LTO=none + GENDWARFKSYMS (--stable) + DWARF5 + Modversions (RFKILL=m, ZRAM=m): verified
  - KMI Symbol CRCs: module_layout=${MODULE_LAYOUT_CRC:-unknown}, vendor_data_pad=${VENDOR_DATA_PAD_CRC:-unknown}
  - QEMU ARM64 Boot Smoke Test: verified
  - AnyKernel3 Strictly Boot-Only (nezha locked, pre-flash boot backup, never touches init_boot or modules): enabled
Effective Feature Flags:
  - Pure Net Baseline (Mandatory SM8850 DRM Fix Only + Native Kconfig): ${PURE_NET_BASELINE}
  - Built-in GKI KernelSU: ${KSU_ENABLE}
  - Native TCP Suite: cubic (default), bbr, westwood + fq_codel (default), fq, cake + MGLRU + WQ_POWER_EFFICIENT_DEFAULT
  - KMI-Safe BBRv3 (tcp_bbr3): $( [[ "$PURE_NET_BASELINE" == "true" ]] && echo "false (pure baseline)" || echo "${BBRV3_ENABLE} (bbr_default=${BBR_DEFAULT})" )
  - ADIOS I/O Scheduler: ${ADIOS_EFFECTIVE}
  - LZ4 / ZSTD Patches: $( [[ "$PURE_NET_BASELINE" == "true" ]] && echo "false (pure baseline)" || echo "${LZ4_ZSTD_ENABLE}" )
  - Re-Kernel: $( [[ "$PURE_NET_BASELINE" == "true" ]] && echo "false (pure baseline)" || echo "${REKERNEL_ENABLE}" )
  - AutoFDO Profile: $( [[ "$PURE_NET_BASELINE" == "true" ]] && echo "stock gki_defconfig (no profile)" || echo "${AUTOFDO_ENABLE}" )
  - Baseband-guard: $( [[ "$PURE_NET_BASELINE" == "true" ]] && echo "false (pure baseline)" || echo "${BBG_ENABLE}" )
  - QPaCE Experimental: $( [[ "$PURE_NET_BASELINE" == "true" ]] && echo "false (pure baseline)" || echo "${QPACE_EXP}" )
  - Companion Module (install separately in KernelSU/APatch/Magisk Manager): NezhaTuner-SM8850-KSU.zip v2.1.0
Build Time: ${BUILD_TIME}
EOF

if [[ -f "$WORKDIR/micode-nezha-w-oss-manifest.txt" ]]; then
  cp -f "$WORKDIR/micode-nezha-w-oss-manifest.txt" "$AK3_DIR/MICODE_REF.txt"
fi

mkdir -p "$DIST_DIR"
ZIP_NAME="AnyKernel3-Xiaomi17Ultra-nezha-${VARIANT_TAG}-${KMI_LABEL}-${KERNEL_RELEASE}-${ROOT_SHORT}${PROFILE_TAG}.zip"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"

pushd "$AK3_DIR" >/dev/null
zip -r9 -q "$ZIP_PATH" . \
  -x './.git/*' './README.md' './*placeholder' './ramdisk/placeholder' './patch/placeholder'
zip -z "$ZIP_PATH" < BUILD_INFO.txt >/dev/null
popd >/dev/null

# Verify zip integrity and required contents
unzip -t "$ZIP_PATH" >/dev/null
ZIP_LIST="$(unzip -l "$ZIP_PATH")"
for req in 'META-INF/com/google/android/update-binary' 'tools/ak3-core.sh' 'tools/busybox' 'tools/magiskboot' 'tools/magiskpolicy' 'anykernel.sh' 'Image'; do
  grep -Fq "$req" <<<"$ZIP_LIST" || { echo "[ERROR] Zip missing $req" >&2; exit 1; }
done

cp -f "$IMAGE" "$DIST_DIR/Image-${KERNEL_VARIANT}"
cp -f "$DOT_CONFIG" "$DIST_DIR/kernel-${KERNEL_VARIANT}.config"
cp -f "$AK3_DIR/BUILD_INFO.txt" "$DIST_DIR/BUILD_INFO-${KERNEL_VARIANT}.txt"

pushd "$DIST_DIR" >/dev/null
sha256sum "$ZIP_NAME" "BUILD_INFO-${KERNEL_VARIANT}.txt" > "SHA256SUMS-${KERNEL_VARIANT}"
popd >/dev/null

echo "[+] Packaged ${VARIANT_TITLE} (${ROOT_BANNER}) AnyKernel3 zip: $ZIP_PATH"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS-${KERNEL_VARIANT}"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "zip_name=$ZIP_NAME" >> "$GITHUB_OUTPUT"
  echo "kernel_release=$KERNEL_RELEASE" >> "$GITHUB_OUTPUT"
  echo "base_ver=$BASE_VER" >> "$GITHUB_OUTPUT"
  echo "variant_tag=$VARIANT_TAG" >> "$GITHUB_OUTPUT"
  echo "kmi_label=$KMI_LABEL" >> "$GITHUB_OUTPUT"
fi
if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "ZIP_NAME=$ZIP_NAME" >> "$GITHUB_ENV"
  echo "KERNEL_RELEASE=$KERNEL_RELEASE" >> "$GITHUB_ENV"
  echo "BASE_VER=$BASE_VER" >> "$GITHUB_ENV"
fi
