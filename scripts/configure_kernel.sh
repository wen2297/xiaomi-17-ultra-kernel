#!/usr/bin/env bash
set -euo pipefail

# Minimal KMI-Safe GKI defconfig configurator for Xiaomi 17 Ultra (nezha / SM8850)
# Uses cctv18/android_gki_kernel_common + LTO_NONE + GENDWARFKSYMS --stable + DWARF5
# so symbol CRCs match stock vendor_dlkm / system_dlkm on HyperOS 4 (6.12.69+) and HyperOS 3 (6.12.23+).
# Pure No-KSU boot kernel (RFKILL=m, ZRAM=m); userspace unified under NezhaControl ROM.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

COMMON_DIR="${1:?Usage: $0 <common_kernel_dir>}"
DEFCONFIG="$COMMON_DIR/arch/arm64/configs/gki_defconfig"
KCONFIG_TOOL="$COMMON_DIR/scripts/config"

KERNEL_BRANCH="${KERNEL_BRANCH:-$GKI_DEFAULT_BRANCH}"
KERNEL_SUFFIX="${KERNEL_SUFFIX:-android16-6-nezha}"
ADIOS_ENABLE="${ADIOS_ENABLE:-true}"
BBRV3_ENABLE="${BBRV3_ENABLE:-true}"

if [[ ! -f "$DEFCONFIG" ]]; then
  echo "[ERROR] gki_defconfig not found: $DEFCONFIG" >&2
  exit 1
fi

if [[ ! "$KERNEL_SUFFIX" =~ ^[a-zA-Z0-9._-]+$ ]]; then
  echo "[ERROR] Invalid KERNEL_SUFFIX '${KERNEL_SUFFIX}' (allowed: ^[a-zA-Z0-9._-]+$)." >&2
  exit 1
fi

for flag_name in ADIOS_ENABLE BBRV3_ENABLE; do
  flag_val="${!flag_name}"
  if [[ "$flag_val" != "true" && "$flag_val" != "false" ]]; then
    echo "[ERROR] Invalid ${flag_name}='${flag_val}' (expected 'true' or 'false')." >&2
    exit 1
  fi
done

resolve_nezha_branch_meta "$KERNEL_BRANCH"

CLEAN_SUFFIX="${KERNEL_SUFFIX#-}"
if [[ "$CLEAN_SUFFIX" =~ ^android16-[0-9]+ ]]; then
  CLEAN_SUFFIX="$(sed -E "s/^android16-[0-9]+/${KMI_GEN}/" <<<"$CLEAN_SUFFIX")"
fi
[[ "$CLEAN_SUFFIX" == *-4k ]] || CLEAN_SUFFIX="${CLEAN_SUFFIX}-4k"

if (( ${#CLEAN_SUFFIX} > 55 )); then
  echo "[ERROR] LOCALVERSION '-${CLEAN_SUFFIX}' exceeds 55 chars (risks 64-byte UTS_RELEASE overflow)!" >&2
  exit 1
fi

# Strip -dirty and ${scm_version} and create empty .scmversion
SETLOCALVERSION="$COMMON_DIR/scripts/setlocalversion"
sed -i 's/ -dirty//g' "$SETLOCALVERSION"
sed -i 's/${scm_version}//g' "$SETLOCALVERSION"
: > "$COMMON_DIR/.scmversion"

kcfg() {
  "$KCONFIG_TOOL" --file "$DEFCONFIG" "$@"
}

echo "[+] Configuring minimal KMI-safe gki_defconfig (branch=${KERNEL_BRANCH}, KMI=${KMI_LABEL}, LOCALVERSION=-${CLEAN_SUFFIX}, BBRV3=${BBRV3_ENABLE}, ADIOS=${ADIOS_ENABLE})..."

# Core ABI / KMI red lines (LTO_NONE + GENDWARFKSYMS + DWARF5 + RFKILL=m + ZRAM=m)
# + native network / EROFS / MGLRU / power / tmpfs options for NezhaControl ROM
# + explicit disable of KSU and unintended cctv18 extras
kcfg \
  --set-str LOCALVERSION "-${CLEAN_SUFFIX}" \
  --disable LOCALVERSION_AUTO \
  --disable HEADERS_INSTALL \
  --disable TRIM_UNUSED_KSYMS \
  --disable MODULE_SIG_FORCE \
  --disable MODULE_SIG_PROTECT \
  --set-str MODULE_SIG_PROTECT_LIST "" \
  --enable LTO_NONE \
  --disable LTO_CLANG_THIN \
  --disable LTO_CLANG_FULL \
  --enable MODVERSIONS \
  --enable GENDWARFKSYMS \
  --enable DEBUG_INFO_DWARF5 \
  --module RFKILL \
  --module ZRAM \
  --enable STACKPROTECTOR_STRONG \
  --enable CC_OPTIMIZE_FOR_PERFORMANCE \
  --disable CC_OPTIMIZE_FOR_SIZE \
  --enable KASAN_HW_TAGS \
  --enable KFENCE \
  --enable SOFTLOCKUP_DETECTOR \
  --enable KPROBES \
  --enable HZ_250 \
  --enable PREEMPT \
  --enable LIST_HARDENED \
  --enable CPU_IDLE_GOV_TEO \
  --disable WQ_WATCHDOG \
  --disable PID_IN_CONTEXTIDR \
  --enable SERIAL_AMBA_PL011_CONSOLE \
  --enable EROFS_FS \
  --enable EROFS_FS_ZIP \
  --enable LZ4_DECOMPRESS \
  --enable TCP_CONG_ADVANCED \
  --enable TCP_CONG_CUBIC \
  --enable TCP_CONG_BBR \
  --enable TCP_CONG_WESTWOOD \
  --disable DEFAULT_CUBIC \
  --enable NET_SCH_FQ \
  --enable NET_SCH_FQ_CODEL \
  --enable NET_SCH_CAKE \
  --enable NET_SCH_DEFAULT \
  --disable DEFAULT_FQ_CODEL \
  --enable DEFAULT_FQ \
  --set-str DEFAULT_NET_SCH "fq" \
  --enable LRU_GEN \
  --enable LRU_GEN_ENABLED \
  --enable WQ_POWER_EFFICIENT_DEFAULT \
  --enable CRYPTO_AES_ARM64_CE_CCM \
  --enable TMPFS_XATTR \
  --enable TMPFS_POSIX_ACL \
  --disable KSU \
  --disable KSU_SUSFS \
  --disable REKERNEL \
  --disable REKERNEL_NETWORK \
  --disable BBG \
  --disable TCP_CONG_BRUTAL \
  --disable IP_SET \
  --disable IP6_NF_NAT \
  --disable IP6_NF_TARGET_MASQUERADE \
  --disable SYSVIPC

# KMI-safe Writeback Throttling default-on: enable BLK_WBT_MQ ONLY if upstream gki_defconfig already enables BLK_WBT=y
if grep -Fxq 'CONFIG_BLK_WBT=y' "$DEFCONFIG"; then
  kcfg --enable BLK_WBT_MQ
  echo "[+] Upstream BLK_WBT detected (CONFIG_BLK_WBT=y); enforced CONFIG_BLK_WBT_MQ=y (2ms non-rotational default)."
else
  echo "[INFO] CONFIG_BLK_WBT is not enabled in upstream gki_defconfig; skipping BLK_WBT_MQ to protect KMI."
fi

# KMI-safe Transparent Hugepages: set MADVISE ONLY if upstream gki_defconfig already enables THP
if grep -Fxq 'CONFIG_TRANSPARENT_HUGEPAGE=y' "$DEFCONFIG"; then
  kcfg --enable TRANSPARENT_HUGEPAGE_MADVISE --disable TRANSPARENT_HUGEPAGE_ALWAYS
  echo "[+] Upstream THP detected (CONFIG_TRANSPARENT_HUGEPAGE=y); enforced CONFIG_TRANSPARENT_HUGEPAGE_MADVISE=y."
else
  echo "[INFO] CONFIG_TRANSPARENT_HUGEPAGE is not enabled in upstream gki_defconfig; skipping THP_MADVISE to protect KMI (mm_struct)."
fi

# KMI-safe RCU Lazy: enforce default-on ONLY if upstream gki_defconfig already enables CONFIG_RCU_LAZY=y
RCU_LAZY_EFFECTIVE="false"
if grep -Fxq 'CONFIG_RCU_LAZY=y' "$DEFCONFIG"; then
  kcfg --enable RCU_LAZY --disable RCU_LAZY_DEFAULT_OFF
  RCU_LAZY_EFFECTIVE="true"
  echo "[+] Upstream RCU Lazy detected (CONFIG_RCU_LAZY=y); enforced default-on (CONFIG_RCU_LAZY_DEFAULT_OFF=n)."
else
  echo "[INFO] CONFIG_RCU_LAZY is not enabled in upstream gki_defconfig; skipping RCU_LAZY to protect KMI (rcu_data/rcu_segcblist)."
fi

# EROFS per-CPU high-priority async decompression kthreads (enable if present in branch Kconfig)
if [[ -f "$COMMON_DIR/fs/erofs/Kconfig" ]] && \
   grep -Eq '^config EROFS_FS_PCPU_KTHREAD([[:space:]]|$)' "$COMMON_DIR/fs/erofs/Kconfig"; then
  kcfg --enable EROFS_FS_PCPU_KTHREAD
  if grep -Eq '^config EROFS_FS_PCPU_KTHREAD_HIPRI([[:space:]]|$)' "$COMMON_DIR/fs/erofs/Kconfig"; then
    kcfg --enable EROFS_FS_PCPU_KTHREAD_HIPRI
  fi
  echo "[+] EROFS per-CPU high-priority decompression kthreads enabled."
else
  echo "[INFO] EROFS_FS_PCPU_KTHREAD not present in fs/erofs/Kconfig on this branch, skipping."
fi

# Optional KMI-Safe BBRv3 (registered as "bbr3"; becomes boot default when enabled, otherwise falls back to mainline "bbr")
if [[ "$BBRV3_ENABLE" == "true" ]]; then
  if [[ ! -f "$COMMON_DIR/net/ipv4/tcp_bbr3.c" ]] || \
     ! grep -q '^config TCP_CONG_BBR3' "$COMMON_DIR/net/ipv4/Kconfig" || \
     ! grep -q '^	config DEFAULT_BBR3' "$COMMON_DIR/net/ipv4/Kconfig"; then
    echo "[ERROR] BBRV3_ENABLE=true but net/ipv4/tcp_bbr3.c or config TCP_CONG_BBR3/DEFAULT_BBR3 is missing!" >&2
    exit 1
  fi
  kcfg \
    --enable TCP_CONG_BBR3 \
    --disable DEFAULT_BBR \
    --enable DEFAULT_BBR3 \
    --set-str DEFAULT_TCP_CONG "bbr3"
  echo "[+] KMI-Safe BBRv3 (CONFIG_TCP_CONG_BBR3=y, boot default='bbr3') enabled."
else
  kcfg \
    --disable TCP_CONG_BBR3 \
    --disable DEFAULT_BBR3 \
    --enable DEFAULT_BBR \
    --set-str DEFAULT_TCP_CONG "bbr"
  echo "[+] KMI-Safe BBRv3 disabled (BBRV3_ENABLE=${BBRV3_ENABLE}); boot default is mainline 'bbr'."
fi

# Optional ADIOS I/O scheduler (auto-detects branch Kconfig support)
ADIOS_EFFECTIVE="false"
if [[ "$ADIOS_ENABLE" == "true" ]] && \
   [[ -f "$COMMON_DIR/block/Kconfig.iosched" ]] && \
   grep -q '^config MQ_IOSCHED_ADIOS' "$COMMON_DIR/block/Kconfig.iosched"; then
  kcfg --enable MQ_IOSCHED_ADIOS --enable MQ_IOSCHED_DEFAULT_ADIOS
  ADIOS_EFFECTIVE="true"
  echo "[+] ADIOS I/O scheduler enabled."
else
  kcfg --disable MQ_IOSCHED_ADIOS --disable MQ_IOSCHED_DEFAULT_ADIOS
  ADIOS_EFFECTIVE="false"
  echo "[+] ADIOS I/O scheduler disabled (ADIOS_ENABLE=${ADIOS_ENABLE})."
fi

if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "KMI_LABEL=${KMI_LABEL}" >> "$GITHUB_ENV"
  echo "ADIOS_EFFECTIVE=${ADIOS_EFFECTIVE}" >> "$GITHUB_ENV"
  echo "RCU_LAZY_EFFECTIVE=${RCU_LAZY_EFFECTIVE}" >> "$GITHUB_ENV"
fi

echo "[+] Minimal gki_defconfig configured cleanly (LTO_NONE + GENDWARFKSYMS, RFKILL=m, ZRAM=m, KSU=n, BBRv3=${BBRV3_ENABLE}, ADIOS=${ADIOS_EFFECTIVE}, RCU_LAZY=${RCU_LAZY_EFFECTIVE})."
