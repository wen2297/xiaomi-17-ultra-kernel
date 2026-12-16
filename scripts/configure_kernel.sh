#!/usr/bin/env bash
set -euo pipefail

# Configure gki_defconfig and dual-KMI localversion for Xiaomi 17 Ultra (nezha / SM8850)
# Supports:
#   - Dual KMI generation mapping:
#       android16-6.12-2025-06 (6.12.23) -> android16-5 (KMI5-HyperOS3)
#       android16-6.12-2026-03 (6.12.69) / android16-6.12-2026-12 (6.12.97) -> android16-6 (KMI6-HyperOS4)
#   - Variants:
#       hyperos : Official HyperOS 3/4 (Re-Kernel off by default; opt-in via REKERNEL_ENABLE=true)
#       aosp    : AOSP / LineageOS / PixelOS / Evolution X (pure cgroup v2 freezer + NTSync)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_FRAGMENT="$REPO_ROOT/configs/nezha_perf_power.fragment"

COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
DEFCONFIG="$COMMON_DIR/arch/arm64/configs/gki_defconfig"
KCONFIG_TOOL="$COMMON_DIR/scripts/config"

KERNEL_BRANCH="${KERNEL_BRANCH:-android16-6.12-2026-03}"
KERNEL_VARIANT="${KERNEL_VARIANT:-hyperos}"
VARIANT_FRAGMENT="$REPO_ROOT/configs/nezha_${KERNEL_VARIANT}.fragment"

if [[ ! -f "$DEFCONFIG" ]]; then
  echo "[ERROR] gki_defconfig not found: $DEFCONFIG" >&2
  exit 1
fi
if [[ ! -f "$BASE_FRAGMENT" ]]; then
  echo "[ERROR] Base fragment not found: $BASE_FRAGMENT" >&2
  exit 1
fi
if [[ ! -f "$VARIANT_FRAGMENT" ]]; then
  echo "[ERROR] Variant fragment not found for '${KERNEL_VARIANT}': $VARIANT_FRAGMENT" >&2
  exit 1
fi

# 1. Determine KMI generation & HyperOS target from selected GKI branch
case "$KERNEL_BRANCH" in
  android16-6.12-2025-06)
    KMI_GEN="android16-5"
    KMI_LABEL="KMI5-HyperOS3"
    DEFAULT_OS_TAG="hyperos3"
    ;;
  android16-6.12-2026-03|android16-6.12-2026-12)
    KMI_GEN="android16-6"
    KMI_LABEL="KMI6-HyperOS4"
    DEFAULT_OS_TAG="hyperos4"
    ;;
  *)
    KMI_GEN="android16-6"
    KMI_LABEL="KMI6-HyperOS4"
    DEFAULT_OS_TAG="hyperos4"
    ;;
esac

# Build clean UTS_RELEASE localversion suffix
if [[ -n "${KERNEL_SUFFIX:-}" ]]; then
  CLEAN_SUFFIX="${KERNEL_SUFFIX#-}"
  # Auto-align android16-5 / android16-6 prefix with detected KMI generation
  CLEAN_SUFFIX="$(sed -E "s/^android16-[0-9]+/${KMI_GEN}/" <<<"$CLEAN_SUFFIX")"
  if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
    CLEAN_SUFFIX="$(sed -E 's/hyperos[0-9]*/aosp/g' <<<"$CLEAN_SUFFIX")"
    [[ "$CLEAN_SUFFIX" == *aosp* ]] || CLEAN_SUFFIX="${CLEAN_SUFFIX}-aosp"
  else
    CLEAN_SUFFIX="$(sed -E "s/hyperos[0-9]*/${DEFAULT_OS_TAG}/g" <<<"$CLEAN_SUFFIX")"
  fi
else
  if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
    CLEAN_SUFFIX="${KMI_GEN}-nezha-aosp"
  else
    CLEAN_SUFFIX="${KMI_GEN}-nezha-${DEFAULT_OS_TAG}"
  fi
fi

ADIOS_ENABLE="${ADIOS_ENABLE:-true}"
REKERNEL_ENABLE="${REKERNEL_ENABLE:-false}"
BBG_ENABLE="${BBG_ENABLE:-false}"
BBRV3_ENABLE="${BBRV3_ENABLE:-true}"
BBR_DEFAULT="${BBR_DEFAULT:-false}"
QPACE_EXP="${QPACE_EXP:-false}"
AUTOFDO_ENABLE="${AUTOFDO_ENABLE:-false}"

echo "[+] Configuring Xiaomi 17 Ultra (nezha): branch=${KERNEL_BRANCH} KMI=${KMI_GEN} (${KMI_LABEL}) variant=${KERNEL_VARIANT} LOCALVERSION=-${CLEAN_SUFFIX}"

# Clean -dirty / scm_version suffixes
SETLOCALVERSION="$COMMON_DIR/scripts/setlocalversion"
sed -i 's/ -dirty//g' "$SETLOCALVERSION"
sed -i 's/${scm_version}//g' "$SETLOCALVERSION"

# Helper wrapping kernel tree's scripts/config
kcfg() {
  "$KCONFIG_TOOL" --file "$DEFCONFIG" "$@"
}

kcfg --set-str LOCALVERSION "-${CLEAN_SUFFIX}"

# 2. Append common base and variant fragments
{
  echo ""
  echo "# === Xiaomi 17 Ultra (nezha / SM8850) Common Base Fragment ==="
  grep -vE '^[[:space:]]*(#|$)' "$BASE_FRAGMENT"
  echo ""
  echo "# === Variant Fragment: ${KERNEL_VARIANT} ==="
  grep -vE '^[[:space:]]*(#|$)' "$VARIANT_FRAGMENT"
} >> "$DEFCONFIG"

# 3. KMI-safe BBRv3 & default TCP congestion control
if [[ "$BBRV3_ENABLE" == "true" ]]; then
  kcfg --enable TCP_CONG_BBR3
else
  kcfg --disable TCP_CONG_BBR3
fi

if [[ "$BBR_DEFAULT" == "true" ]]; then
  if [[ "$BBRV3_ENABLE" == "true" ]]; then
    kcfg --enable DEFAULT_BBR3 --disable DEFAULT_BBR --disable DEFAULT_CUBIC
    kcfg --set-str DEFAULT_TCP_CONG "bbr3"
  else
    kcfg --enable DEFAULT_BBR --disable DEFAULT_CUBIC
    kcfg --set-str DEFAULT_TCP_CONG "bbr"
  fi
else
  kcfg --enable DEFAULT_CUBIC --disable DEFAULT_BBR --disable DEFAULT_BBR3
  kcfg --set-str DEFAULT_TCP_CONG "cubic"
fi

# 4. ADIOS I/O scheduler (auto-detect presence in block/Kconfig.iosched for pure AOSP branches)
ADIOS_EFFECTIVE="false"
if [[ "$ADIOS_ENABLE" == "true" ]]; then
  if [[ -f "$COMMON_DIR/block/Kconfig.iosched" ]] && grep -q '^config MQ_IOSCHED_ADIOS' "$COMMON_DIR/block/Kconfig.iosched"; then
    kcfg --enable MQ_IOSCHED_ADIOS --enable MQ_IOSCHED_DEFAULT_ADIOS
    ADIOS_EFFECTIVE="true"
  else
    echo "[WARN] MQ_IOSCHED_ADIOS not found in block/Kconfig.iosched (pure AOSP branch); auto-disabling ADIOS."
    kcfg --disable MQ_IOSCHED_ADIOS --disable MQ_IOSCHED_DEFAULT_ADIOS
    ADIOS_EFFECTIVE="false"
  fi
else
  kcfg --disable MQ_IOSCHED_ADIOS --disable MQ_IOSCHED_DEFAULT_ADIOS
fi

# 5. Re-Kernel toggle (default false; strictly disabled via scripts/config unless explicitly enabled on hyperos)
if [[ "$KERNEL_VARIANT" == "hyperos" && "$REKERNEL_ENABLE" == "true" ]]; then
  kcfg --enable REKERNEL --enable REKERNEL_NETWORK
else
  kcfg --disable REKERNEL --disable REKERNEL_NETWORK
fi

# 6. Baseband-guard (default false; pinned commit only)
if [[ "$BBG_ENABLE" == "true" ]]; then
  kcfg --enable BBG
else
  kcfg --disable BBG
fi

# 7. Experimental SM8850 QPaCE platform binding (default false)
if [[ "$QPACE_EXP" == "true" ]]; then
  kcfg --enable QCOM_QPACE_EXP
else
  kcfg --disable QCOM_QPACE_EXP
fi

# 8. Optional GKI AutoFDO (default false for faster cold builds; ThinLTO remains always on)
if [[ "$AUTOFDO_ENABLE" == "true" && -f "$COMMON_DIR/gki/aarch64/afdo/kernel.afdo" ]]; then
  echo "[+] AUTOFDO_ENABLE=true and gki/aarch64/afdo/kernel.afdo found; enabling CONFIG_AUTOFDO_CLANG=y"
  kcfg --enable AUTOFDO_CLANG
else
  kcfg --disable AUTOFDO_CLANG
  echo "[+] AutoFDO disabled (AUTOFDO_ENABLE=${AUTOFDO_ENABLE}); using ThinLTO for fast build."
fi

# 9. Enforce strict red lines & KMI-safe trimming (preserve SOFTLOCKUP_DETECTOR, KASAN_HW_TAGS, KFENCE, SCHEDSTATS, FTRACE, ZRAM=m)
kcfg \
  --disable KSU_SUSFS \
  --disable HEADERS_INSTALL \
  --disable WQ_WATCHDOG \
  --disable PID_IN_CONTEXTIDR \
  --disable IP_SET \
  --disable IP6_NF_NAT \
  --disable IP6_NF_TARGET_MASQUERADE \
  --disable SYSVIPC \
  --disable PID_NS \
  --disable USER_NS \
  --disable TCP_CONG_VEGAS \
  --disable TCP_CONG_NV \
  --disable TCP_CONG_HTCP \
  --disable TCP_CONG_BRUTAL

# Ensure boot-only kernel does NOT force CONFIG_ZRAM=y (conflicts with vendor_dlkm zram.ko/mi_memory.ko)
if grep -Fxq 'CONFIG_ZRAM=y' "$DEFCONFIG"; then
  kcfg --module ZRAM
fi

if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "KMI_GEN=${KMI_GEN}" >> "$GITHUB_ENV"
  echo "KMI_LABEL=${KMI_LABEL}" >> "$GITHUB_ENV"
  echo "ADIOS_EFFECTIVE=${ADIOS_EFFECTIVE}" >> "$GITHUB_ENV"
fi

echo "[+] gki_defconfig configured cleanly: KMI=${KMI_LABEL}, variant=${KERNEL_VARIANT}, ADIOS=${ADIOS_EFFECTIVE}, BBRv3=${BBRV3_ENABLE}, ReKernel=${REKERNEL_ENABLE}, QPaCE=${QPACE_EXP}."
