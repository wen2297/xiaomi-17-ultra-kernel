#!/usr/bin/env bash
set -euo pipefail

# Configure gki_defconfig and dual-KMI localversion for Xiaomi 17 Ultra (nezha / SM8850)
# Supports:
#   - Dual KMI generation mapping:
#       android16-6.12-2025-06 (6.12.23) -> android16-5 (KMI5-HyperOS3)
#       android16-6.12-2026-03 (6.12.69) / android16-6.12-2026-12 (6.12.97) -> android16-6 (KMI6-HyperOS4)
#   - PURE_NET_BASELINE=true (default):
#       Zero source patches / zero third-party fragments. Enables only 100% native KMI-safe
#       TCP congestion algorithms (cubic/bbr/westwood), qdiscs (fq/fq_codel/cake), and MGLRU
#       on top of stock gki_defconfig, with optional KSU_ENABLE (default false).
#   - PURE_NET_BASELINE=false:
#       Full custom fragment mode (HyperOS / AOSP) with optional BBRv3, ADIOS, Re-Kernel, BBG, QPaCE.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_FRAGMENT="$REPO_ROOT/configs/nezha_perf_power.fragment"

COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
DEFCONFIG="$COMMON_DIR/arch/arm64/configs/gki_defconfig"
KCONFIG_TOOL="$COMMON_DIR/scripts/config"

KERNEL_BRANCH="${KERNEL_BRANCH:-android16-6.12-2026-03}"
KERNEL_VARIANT="${KERNEL_VARIANT:-hyperos}"
VARIANT_FRAGMENT="$REPO_ROOT/configs/nezha_${KERNEL_VARIANT}.fragment"

KSU_ENABLE="${KSU_ENABLE:-false}"
PURE_NET_BASELINE="${PURE_NET_BASELINE:-true}"

if [[ ! -f "$DEFCONFIG" ]]; then
  echo "[ERROR] gki_defconfig not found: $DEFCONFIG" >&2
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

# Clean -dirty / scm_version suffixes
SETLOCALVERSION="$COMMON_DIR/scripts/setlocalversion"
sed -i 's/ -dirty//g' "$SETLOCALVERSION"
sed -i 's/${scm_version}//g' "$SETLOCALVERSION"

# Helper wrapping kernel tree's scripts/config
kcfg() {
  "$KCONFIG_TOOL" --file "$DEFCONFIG" "$@"
}

kcfg --set-str LOCALVERSION "-${CLEAN_SUFFIX}"
kcfg --disable LOCALVERSION_AUTO --disable HEADERS_INSTALL

# ==============================================================================
# Mode A: PURE_NET_BASELINE=true (Zero source patches, native KMI-Safe Kconfig only)
# ==============================================================================
if [[ "$PURE_NET_BASELINE" == "true" ]]; then
  echo "[+] Configuring PURE NET BASELINE (KMI=${KMI_LABEL}, variant=${KERNEL_VARIANT}, KSU=${KSU_ENABLE}, LOCALVERSION=-${CLEAN_SUFFIX})..."

  # Enable ThinLTO (100% KMI-safe & avoids Full LTO OOM on CI) and lock mandatory GKI baseline options
  kcfg \
    --disable LTO_NONE \
    --disable LTO_CLANG_FULL \
    --enable LTO_CLANG_THIN \
    --enable RFKILL \
    --enable STACKPROTECTOR_STRONG \
    --enable MODVERSIONS \
    --enable KASAN_HW_TAGS \
    --enable KPROBES \
    --enable HZ_250 \
    --enable PREEMPT \
    --enable LIST_HARDENED \
    --enable SERIAL_AMBA_PL011_CONSOLE \
    --enable TCP_CONG_ADVANCED \
    --enable TCP_CONG_CUBIC \
    --enable TCP_CONG_BBR \
    --enable TCP_CONG_WESTWOOD \
    --enable DEFAULT_CUBIC \
    --disable DEFAULT_BBR \
    --set-str DEFAULT_TCP_CONG "cubic" \
    --enable NET_SCH_FQ \
    --enable NET_SCH_FQ_CODEL \
    --enable NET_SCH_CAKE \
    --enable NET_SCH_DEFAULT \
    --enable DEFAULT_FQ_CODEL \
    --enable LRU_GEN \
    --enable LRU_GEN_ENABLED

  # Strictly ensure ZRAM remains a module (never =y on boot-only kernels)
  if grep -Fxq 'CONFIG_ZRAM=y' "$DEFCONFIG"; then
    kcfg --module ZRAM
  fi

  # Optional GKI KernelSU (default false for Horizon Kernel Flasher / init_boot Root users)
  if [[ "$KSU_ENABLE" == "true" ]]; then
    kcfg --enable KSU --disable KSU_DEBUG --disable KSU_SUSFS
  else
    kcfg --disable KSU --disable KSU_SUSFS
  fi

  ADIOS_EFFECTIVE="false"
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    echo "KMI_GEN=${KMI_GEN}" >> "$GITHUB_ENV"
    echo "KMI_LABEL=${KMI_LABEL}" >> "$GITHUB_ENV"
    echo "ADIOS_EFFECTIVE=${ADIOS_EFFECTIVE}" >> "$GITHUB_ENV"
  fi

  echo "[+] Pure Net Baseline gki_defconfig configured cleanly (zero third-party fragments, KSU=${KSU_ENABLE})."
  exit 0
fi

# ==============================================================================
# Mode B: Full Custom Fragment Mode (PURE_NET_BASELINE=false)
# ==============================================================================
if [[ ! -f "$BASE_FRAGMENT" ]]; then
  echo "[ERROR] Base fragment not found: $BASE_FRAGMENT" >&2
  exit 1
fi
if [[ ! -f "$VARIANT_FRAGMENT" ]]; then
  echo "[ERROR] Variant fragment not found for '${KERNEL_VARIANT}': $VARIANT_FRAGMENT" >&2
  exit 1
fi

ADIOS_ENABLE="${ADIOS_ENABLE:-true}"
REKERNEL_ENABLE="${REKERNEL_ENABLE:-false}"
BBG_ENABLE="${BBG_ENABLE:-false}"
BBRV3_ENABLE="${BBRV3_ENABLE:-true}"
BBR_DEFAULT="${BBR_DEFAULT:-false}"
QPACE_EXP="${QPACE_EXP:-false}"
AUTOFDO_ENABLE="${AUTOFDO_ENABLE:-false}"

echo "[+] Configuring Custom Xiaomi 17 Ultra (nezha): branch=${KERNEL_BRANCH} KMI=${KMI_GEN} (${KMI_LABEL}) variant=${KERNEL_VARIANT} KSU=${KSU_ENABLE} LOCALVERSION=-${CLEAN_SUFFIX}"

{
  echo ""
  echo "# === Xiaomi 17 Ultra (nezha / SM8850) Common Base Fragment ==="
  grep -vE '^[[:space:]]*(#|$)' "$BASE_FRAGMENT"
  echo ""
  echo "# === Variant Fragment: ${KERNEL_VARIANT} ==="
  grep -vE '^[[:space:]]*(#|$)' "$VARIANT_FRAGMENT"
} >> "$DEFCONFIG"

# KernelSU toggle
if [[ "$KSU_ENABLE" == "true" ]]; then
  kcfg --enable KSU --disable KSU_DEBUG
else
  kcfg --disable KSU
fi

# KMI-safe BBRv3 & default TCP congestion control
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

# ADIOS I/O scheduler (auto-detect presence in block/Kconfig.iosched)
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

# Re-Kernel toggle
if [[ "$KERNEL_VARIANT" == "hyperos" && "$REKERNEL_ENABLE" == "true" ]]; then
  kcfg --enable REKERNEL --enable REKERNEL_NETWORK
else
  kcfg --disable REKERNEL --disable REKERNEL_NETWORK
fi

# Baseband-guard
if [[ "$BBG_ENABLE" == "true" ]]; then
  kcfg --enable BBG
else
  kcfg --disable BBG
fi

# Experimental SM8850 QPaCE
if [[ "$QPACE_EXP" == "true" ]]; then
  kcfg --enable QCOM_QPACE_EXP
else
  kcfg --disable QCOM_QPACE_EXP
fi

# Optional GKI AutoFDO
if [[ "$AUTOFDO_ENABLE" == "true" && -f "$COMMON_DIR/gki/aarch64/afdo/kernel.afdo" ]]; then
  echo "[+] AUTOFDO_ENABLE=true and gki/aarch64/afdo/kernel.afdo found; enabling CONFIG_AUTOFDO_CLANG=y"
  kcfg --enable AUTOFDO_CLANG
else
  kcfg --disable AUTOFDO_CLANG
  echo "[+] AutoFDO disabled (AUTOFDO_ENABLE=${AUTOFDO_ENABLE}); using ThinLTO for fast build."
fi

# Strict red lines
kcfg \
  --disable KSU_SUSFS \
  --disable HEADERS_INSTALL \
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

if grep -Fxq 'CONFIG_ZRAM=y' "$DEFCONFIG"; then
  kcfg --module ZRAM
fi

if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "KMI_GEN=${KMI_GEN}" >> "$GITHUB_ENV"
  echo "KMI_LABEL=${KMI_LABEL}" >> "$GITHUB_ENV"
  echo "ADIOS_EFFECTIVE=${ADIOS_EFFECTIVE}" >> "$GITHUB_ENV"
fi

echo "[+] gki_defconfig configured cleanly: KMI=${KMI_LABEL}, variant=${KERNEL_VARIANT}, KSU=${KSU_ENABLE}, ADIOS=${ADIOS_EFFECTIVE}, BBRv3=${BBRV3_ENABLE}, ReKernel=${REKERNEL_ENABLE}, QPaCE=${QPACE_EXP}."
