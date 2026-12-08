#!/usr/bin/env bash
set -euo pipefail

# Configure gki_defconfig and localversion for Xiaomi 17 Ultra (nezha / SM8850 / HyperOS 4)
# Consumes configs/nezha_perf_power.fragment as single source of truth, then applies
# workflow feature toggles. Official KernelSU (NO SUSFS).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_FRAGMENT="$REPO_ROOT/configs/nezha_perf_power.fragment"

COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
DEFCONFIG="$COMMON_DIR/arch/arm64/configs/gki_defconfig"

KERNEL_SUFFIX="${KERNEL_SUFFIX:-android16-5-nezha-hyperos4}"
ADIOS_ENABLE="${ADIOS_ENABLE:-true}"
REKERNEL_ENABLE="${REKERNEL_ENABLE:-true}"
BBG_ENABLE="${BBG_ENABLE:-true}"
BETTER_NET="${BETTER_NET:-true}"
BBR_DEFAULT="${BBR_DEFAULT:-false}"

if [[ ! -f "$DEFCONFIG" ]]; then
  echo "[ERROR] gki_defconfig not found: $DEFCONFIG" >&2
  exit 1
fi
if [[ ! -f "$BASE_FRAGMENT" ]]; then
  echo "[ERROR] Base fragment not found: $BASE_FRAGMENT" >&2
  exit 1
fi

echo "[+] Applying Xiaomi 17 Ultra (nezha) config from $BASE_FRAGMENT..."

# Clean -dirty suffix & set clean UTS_RELEASE localversion
SETLOCALVERSION="$COMMON_DIR/scripts/setlocalversion"
sed -i 's/ -dirty//g' "$SETLOCALVERSION"
sed -i 's/${scm_version}//g' "$SETLOCALVERSION"

CLEAN_SUFFIX="${KERNEL_SUFFIX#-}"
sed -i "s|^CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"-${CLEAN_SUFFIX}\"|" "$DEFCONFIG"

# Append single-source-of-truth base fragment (strip comments/blank lines cleanly)
{
  echo ""
  echo "# === Xiaomi 17 Ultra (nezha / SM8850 / HyperOS 4) Base Fragment ==="
  grep -vE '^[[:space:]]*(#|$)' "$BASE_FRAGMENT"
} >> "$DEFCONFIG"

if [[ "$BBR_DEFAULT" == "true" ]]; then
  echo 'CONFIG_DEFAULT_TCP_CONG="bbr"' >> "$DEFCONFIG"
  echo 'CONFIG_DEFAULT_BBR=y' >> "$DEFCONFIG"
else
  echo 'CONFIG_DEFAULT_TCP_CONG="cubic"' >> "$DEFCONFIG"
  echo 'CONFIG_DEFAULT_CUBIC=y' >> "$DEFCONFIG"
fi

if [[ "$ADIOS_ENABLE" == "true" ]]; then
  cat >> "$DEFCONFIG" <<'EOF'
CONFIG_MQ_IOSCHED_ADIOS=y
CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y
EOF
fi

if [[ "$REKERNEL_ENABLE" == "true" ]]; then
  cat >> "$DEFCONFIG" <<'EOF'
CONFIG_REKERNEL=y
CONFIG_REKERNEL_NETWORK=y
EOF
fi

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

if [[ "$BBG_ENABLE" == "true" ]]; then
  echo "CONFIG_BBG=y" >> "$DEFCONFIG"
fi

# Strictly ensure NO SUSFS options exist
sed -i '/CONFIG_KSU_SUSFS/d' "$DEFCONFIG"

echo "[+] gki_defconfig configured with LOCALVERSION=-${CLEAN_SUFFIX} (Official KernelSU, NO SUSFS)."
