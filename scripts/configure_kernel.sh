#!/usr/bin/env bash
set -euo pipefail

# Configure gki_defconfig and localversion for Xiaomi 17 Ultra (nezha / SM8850)
# Supports two purpose-built variants:
#   - hyperos : Official Xiaomi HyperOS 4 (with Re-Kernel + Netlink tombstone support)
#   - aosp    : AOSP / LineageOS / PixelOS / Evolution X (pure cgroup v2 freezer, NTSync, POSIX/NS)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_FRAGMENT="$REPO_ROOT/configs/nezha_perf_power.fragment"

COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
DEFCONFIG="$COMMON_DIR/arch/arm64/configs/gki_defconfig"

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

# Determine variant-specific default suffix
if [[ -n "${KERNEL_SUFFIX:-}" ]]; then
  BASE_SUFFIX="${KERNEL_SUFFIX#-}"
  if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
    # Replace -hyperos4 or append -aosp so both variants have distinct UTS_RELEASE
    if [[ "$BASE_SUFFIX" == *hyperos* ]]; then
      CLEAN_SUFFIX="${BASE_SUFFIX/hyperos4/aosp}"
      CLEAN_SUFFIX="${CLEAN_SUFFIX/hyperos/aosp}"
    elif [[ "$BASE_SUFFIX" != *aosp* ]]; then
      CLEAN_SUFFIX="${BASE_SUFFIX}-aosp"
    else
      CLEAN_SUFFIX="$BASE_SUFFIX"
    fi
  else
    CLEAN_SUFFIX="$BASE_SUFFIX"
  fi
else
  if [[ "$KERNEL_VARIANT" == "aosp" ]]; then
    CLEAN_SUFFIX="android16-5-nezha-aosp"
  else
    CLEAN_SUFFIX="android16-5-nezha-hyperos4"
  fi
fi

ADIOS_ENABLE="${ADIOS_ENABLE:-true}"
REKERNEL_ENABLE="${REKERNEL_ENABLE:-true}"
BBG_ENABLE="${BBG_ENABLE:-true}"
BETTER_NET="${BETTER_NET:-true}"
BBR_DEFAULT="${BBR_DEFAULT:-false}"

echo "[+] Applying Xiaomi 17 Ultra (nezha) config for variant '${KERNEL_VARIANT}' (LOCALVERSION=-${CLEAN_SUFFIX})..."

# Clean -dirty suffix & set clean UTS_RELEASE localversion
SETLOCALVERSION="$COMMON_DIR/scripts/setlocalversion"
sed -i 's/ -dirty//g' "$SETLOCALVERSION"
sed -i 's/${scm_version}//g' "$SETLOCALVERSION"

sed -i "s|^CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"-${CLEAN_SUFFIX}\"|" "$DEFCONFIG"

# 1. Append single-source-of-truth common base fragment
{
  echo ""
  echo "# === Xiaomi 17 Ultra (nezha / SM8850) Common Base Fragment ==="
  grep -vE '^[[:space:]]*(#|$)' "$BASE_FRAGMENT"
  echo ""
  echo "# === Variant Fragment: ${KERNEL_VARIANT} ==="
  grep -vE '^[[:space:]]*(#|$)' "$VARIANT_FRAGMENT"
} >> "$DEFCONFIG"

# 2. TCP default congestion control
if [[ "$BBR_DEFAULT" == "true" ]]; then
  echo 'CONFIG_DEFAULT_TCP_CONG="bbr"' >> "$DEFCONFIG"
  echo 'CONFIG_DEFAULT_BBR=y' >> "$DEFCONFIG"
else
  echo 'CONFIG_DEFAULT_TCP_CONG="cubic"' >> "$DEFCONFIG"
  echo 'CONFIG_DEFAULT_CUBIC=y' >> "$DEFCONFIG"
fi

# 3. ADIOS I/O scheduler
if [[ "$ADIOS_ENABLE" == "true" ]]; then
  cat >> "$DEFCONFIG" <<'EOF'
CONFIG_MQ_IOSCHED_ADIOS=y
CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y
EOF
fi

# 4. Re-Kernel toggle (enabled on HyperOS when REKERNEL_ENABLE=true; kept off on AOSP)
if [[ "$KERNEL_VARIANT" == "hyperos" && "$REKERNEL_ENABLE" == "false" ]]; then
  sed -i '/CONFIG_REKERNEL/d' "$DEFCONFIG"
  echo "CONFIG_REKERNEL=n" >> "$DEFCONFIG"
fi

# 5. Advanced Netfilter / IPSet / IPv6 NAT
if [[ "$BETTER_NET" == "true" ]]; then
  cat >> "$DEFCONFIG" <<'EOF'
CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y
CONFIG_NETFILTER_XT_SET=y
CONFIG_IP_SET=y
CONFIG_IP_SET_MAX=65534
CONFIG_IP_SET_BITMAP_IP=y
CONFIG_IP_SET_BITMAP_IPMAC=y
CONFIG_IP_SET_BITMAP_PORT=y
CONFIG_IP_SET_HASH_IP=y
CONFIG_IP_SET_HASH_IPMARK=y
CONFIG_IP_SET_HASH_IPPORT=y
CONFIG_IP_SET_HASH_IPPORTIP=y
CONFIG_IP_SET_HASH_IPPORTNET=y
CONFIG_IP_SET_HASH_IPMAC=y
CONFIG_IP_SET_HASH_MAC=y
CONFIG_IP_SET_HASH_NETPORTNET=y
CONFIG_IP_SET_HASH_NET=y
CONFIG_IP_SET_HASH_NETNET=y
CONFIG_IP_SET_HASH_NETPORT=y
CONFIG_IP_SET_HASH_NETIFACE=y
CONFIG_IP_SET_LIST_SET=y
CONFIG_IP6_NF_NAT=y
CONFIG_IP6_NF_TARGET_MASQUERADE=y
EOF
fi

# 6. Baseband-guard
if [[ "$BBG_ENABLE" == "true" ]]; then
  echo "CONFIG_BBG=y" >> "$DEFCONFIG"
fi

# Strictly ensure NO SUSFS options exist
sed -i '/CONFIG_KSU_SUSFS/d' "$DEFCONFIG"

echo "[+] gki_defconfig configured: variant=${KERNEL_VARIANT}, LOCALVERSION=-${CLEAN_SUFFIX} (Official KernelSU, NO SUSFS)."
