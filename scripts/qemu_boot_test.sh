#!/usr/bin/env bash
set -euo pipefail

# Layer 2 Anti-Brick Gate: Rootless QEMU ARM64 Boot Smoke Test (with --preflight mode)
# Modes:
#   1) scripts/qemu_boot_test.sh --preflight <workdir>
#      Fast (<5s) pre-compile check: verifies qemu-system-aarch64, ARM64 static BusyBox,
#      and QEMU virt machine/ROM flags (-nic none) before spending time on `make Image`.
#   2) scripts/qemu_boot_test.sh <kernel_image> <workdir> <log_output>
#      Full rootless ARM64 boot smoke test with /dev/console & /dev/null in initramfs,
#      CRLF stripping, 120s timeout (TCG + MTE/KASAN), TCP/BBRv3/ADIOS + zero-panic assertions.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

BBRV3_ENABLE="${BBRV3_ENABLE:-true}"
ADIOS_EFFECTIVE="${ADIOS_EFFECTIVE:-false}"
RCU_LAZY_EFFECTIVE="${RCU_LAZY_EFFECTIVE:-auto}"

for flag_name in BBRV3_ENABLE ADIOS_EFFECTIVE; do
  flag_val="${!flag_name}"
  if [[ "$flag_val" != "true" && "$flag_val" != "false" ]]; then
    echo "[ERROR] Invalid ${flag_name}='${flag_val}' (expected 'true' or 'false')." >&2
    exit 1
  fi
done
if [[ "$RCU_LAZY_EFFECTIVE" != "auto" && "$RCU_LAZY_EFFECTIVE" != "true" && "$RCU_LAZY_EFFECTIVE" != "false" ]]; then
  echo "[ERROR] Invalid RCU_LAZY_EFFECTIVE='${RCU_LAZY_EFFECTIVE}' (expected 'auto', 'true', or 'false')." >&2
  exit 1
fi

# Build rootless SVR4 newc initramfs.cpio.gz from a gen_init_cpio manifest (zero sudo)
build_rootless_initramfs() {
  local workdir="$1"
  local manifest="$2"
  local out_gz="$3"
  local gen_cpio="$workdir/common/out/usr/gen_init_cpio"

  if [[ -x "$gen_cpio" ]]; then
    "$gen_cpio" "$manifest" | gzip -9 > "$out_gz"
    return 0
  fi

  python3 - "$manifest" <<'PY' | gzip -9 > "$out_gz"
import os, stat, sys

manifest_path = sys.argv[1]
ino = 1

def pad4(n):
    rem = n % 4
    return b"\x00" * ((4 - rem) % 4)

def write_entry(out, name, mode, payload=b"", rdev_maj=0, rdev_min=0, nlink=1):
    global ino
    name_b = name.lstrip("/").encode("utf-8") + b"\x00"
    hdr = (
        "070701"
        f"{ino:08X}{mode:08X}{0:08X}{0:08X}{nlink:08X}{0:08X}"
        f"{len(payload):08X}{0:08X}{0:08X}{rdev_maj:08X}{rdev_min:08X}"
        f"{len(name_b):08X}{0:08X}"
    ).encode("ascii")
    ino += 1
    out.write(hdr)
    out.write(name_b)
    out.write(pad4(len(hdr) + len(name_b)))
    if payload:
        out.write(payload)
        out.write(pad4(len(payload)))

buf = sys.stdout.buffer
with open(manifest_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        kind = parts[0]
        if kind == "dir":
            write_entry(buf, parts[1], stat.S_IFDIR | int(parts[2], 8), nlink=2)
        elif kind == "nod":
            dev_type = stat.S_IFCHR if parts[5] == "c" else stat.S_IFBLK
            write_entry(buf, parts[1], dev_type | int(parts[2], 8),
                        rdev_maj=int(parts[6]), rdev_min=int(parts[7]))
        elif kind == "slink":
            write_entry(buf, parts[1], stat.S_IFLNK | int(parts[3], 8),
                        payload=parts[2].encode("utf-8"))
        elif kind == "file":
            with open(parts[2], "rb") as src:
                data = src.read()
            write_entry(buf, parts[1], stat.S_IFREG | int(parts[3], 8), payload=data)
        else:
            raise ValueError(f"Unsupported manifest entry: {line}")

ino = 0
write_entry(buf, "TRAILER!!!", 0, nlink=1)
PY
}

run_qemu_preflight() {
  local workdir="$1"
  echo "[+] [Pre-Flight] Verifying QEMU ARM64 environment & static BusyBox..."

  if ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
    echo "[ERROR] qemu-system-aarch64 is not installed!" >&2
    exit 1
  fi

  ensure_magisk_arm64_tools "$workdir" busybox
  echo "    -> Verified static ARM64-v8a BusyBox: $ARM64_BUSYBOX"

  # Dry-start QEMU in paused (-S) mode with exact target machine/CPU/-nic none flags
  # to immediately catch missing ROMs (e.g. efi-virtio.rom) or invalid machine options.
  local probe_log="$workdir/qemu_preflight_probe.log"
  set +e
  timeout 2s qemu-system-aarch64 \
    -M virt,gic-version=3 \
    -accel tcg,thread=multi \
    -cpu max,pauth-impdef=on \
    -smp 2 \
    -m 128M \
    -nic none \
    -nographic \
    -no-reboot \
    -S \
    > "$probe_log" 2>&1
  local rc=$?
  set -e

  if (( rc != 0 && rc != 124 )) || grep -Eqi 'failed to find romfile|invalid|cannot|error:' "$probe_log"; then
    echo "[ERROR] QEMU pre-flight probe failed (rc=${rc}):" >&2
    cat "$probe_log" >&2
    rm -f "$probe_log"
    exit 1
  fi
  rm -f "$probe_log"
  echo "[+] [Pre-Flight] QEMU ARM64 machine, ROMs (-nic none), and static BusyBox verified OK."
}

if [[ "${1:-}" == "--preflight" ]]; then
  WORKDIR="${2:?Usage: $0 --preflight <workdir>}"
  run_qemu_preflight "$WORKDIR"
  exit 0
fi

IMAGE="${1:?Usage: $0 <kernel_image> <workdir> <log_output>}"
WORKDIR="${2:?Usage: $0 <kernel_image> <workdir> <log_output>}"
LOG_OUT="${3:?Usage: $0 <kernel_image> <workdir> <log_output>}"

if [[ ! -f "$IMAGE" ]]; then
  echo "[ERROR] Kernel Image not found for QEMU test: $IMAGE" >&2
  exit 1
fi
if ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
  echo "[ERROR] qemu-system-aarch64 is not installed!" >&2
  exit 1
fi

QEMU_DIR="$WORKDIR/qemu_smoke"
INIT_SCRIPT="$QEMU_DIR/init.sh"
CPIO_MANIFEST="$QEMU_DIR/initramfs.list"
INITRD_IMG="$QEMU_DIR/initramfs.cpio.gz"

rm -rf "$QEMU_DIR"
mkdir -p "$QEMU_DIR" "$(dirname "$LOG_OUT")"

ensure_magisk_arm64_tools "$WORKDIR" busybox

printf '#!/bin/busybox sh\nBBRV3_ENABLE="%s"\n' "$BBRV3_ENABLE" > "$INIT_SCRIPT"
cat >> "$INIT_SCRIPT" <<'EOF'
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
/bin/busybox mount -t securityfs securityfs /sys/kernel/security 2>/dev/null || true

/bin/busybox echo "=== NEZHA_QEMU_SMOKE_BEGIN ==="
/bin/busybox echo "UNAME=$(/bin/busybox uname -r)"
/bin/busybox echo "TCP_CONG_AVAIL=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_CONG_CUR=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "DEFAULT_QDISC=$(/bin/busybox cat /proc/sys/net/core/default_qdisc 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_MTU_PROBING=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_mtu_probing 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_SLOW_START_AFTER_IDLE=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_slow_start_after_idle 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_KEEPALIVE_TIME=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_keepalive_time 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_KEEPALIVE_INTVL=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_keepalive_intvl 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_KEEPALIVE_PROBES=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_keepalive_probes 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_ECN=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_FASTOPEN=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_fastopen 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "RMEM_MAX=$(/bin/busybox cat /proc/sys/net/core/rmem_max 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "WMEM_MAX=$(/bin/busybox cat /proc/sys/net/core/wmem_max 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "NETDEV_MAX_BACKLOG=$(/bin/busybox cat /proc/sys/net/core/netdev_max_backlog 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "NETDEV_BUDGET=$(/bin/busybox cat /proc/sys/net/core/netdev_budget 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_RMEM=$(/bin/busybox tr '\t' ' ' < /proc/sys/net/ipv4/tcp_rmem 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_WMEM=$(/bin/busybox tr '\t' ' ' < /proc/sys/net/ipv4/tcp_wmem 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "LRU_GEN_ENABLED=$(/bin/busybox cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "RCU_LAZY_PARAM=$(/bin/busybox cat /sys/module/rcutree/parameters/enable_rcu_lazy 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "SECURITY_LSM=$(/bin/busybox cat /sys/kernel/security/lsm 2>/dev/null || /bin/busybox echo n/a)"
if [ "$BBRV3_ENABLE" = "true" ]; then
  if /bin/busybox sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    /bin/busybox echo "BBR3_SWITCH_METHOD=sysctl"
  else
    /bin/busybox echo bbr > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || true
    /bin/busybox echo "BBR3_SWITCH_METHOD=procfs"
  fi
  /bin/busybox echo "TCP_CONG_FALLBACK_SWITCH=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
  if ! /bin/busybox sysctl -w net.ipv4.tcp_congestion_control=bbr3 >/dev/null 2>&1; then
    /bin/busybox echo bbr3 > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || true
  fi
  /bin/busybox echo "TCP_CONG_BBR3_RESTORE=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
  /bin/busybox echo "BBR3_PARAM_BETA=$(/bin/busybox cat /sys/module/tcp_bbr3/parameters/bbr3_beta 2>/dev/null || /bin/busybox echo n/a)"
  /bin/busybox echo 180 > /sys/module/tcp_bbr3/parameters/bbr3_beta 2>/dev/null || true
  /bin/busybox echo "BBR3_PARAM_BETA_WR=$(/bin/busybox cat /sys/module/tcp_bbr3/parameters/bbr3_beta 2>/dev/null || /bin/busybox echo n/a)"
  /bin/busybox echo 179 > /sys/module/tcp_bbr3/parameters/bbr3_beta 2>/dev/null || true
  /bin/busybox echo "BBR3_PARAM_BETA_RESTORE=$(/bin/busybox cat /sys/module/tcp_bbr3/parameters/bbr3_beta 2>/dev/null || /bin/busybox echo n/a)"
fi
/bin/busybox echo "NEZHA_QEMU_BOOT_OK"
/bin/busybox echo "=== NEZHA_QEMU_SMOKE_END ==="

/bin/busybox echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true
/bin/busybox echo o > /proc/sysrq-trigger 2>/dev/null || true
while true; do /bin/busybox sleep 60; done
EOF
chmod 0755 "$INIT_SCRIPT"

cat > "$CPIO_MANIFEST" <<EOF
dir /bin 0755 0 0
dir /dev 0755 0 0
dir /proc 0755 0 0
dir /sys 0755 0 0
dir /sbin 0755 0 0
nod /dev/console 0600 0 0 c 5 1
nod /dev/null 0666 0 0 c 1 3
file /bin/busybox ${ARM64_BUSYBOX} 0755 0 0
slink /bin/sh busybox 0777 0 0
slink /bin/mount busybox 0777 0 0
slink /bin/cat busybox 0777 0 0
slink /bin/echo busybox 0777 0 0
slink /bin/uname busybox 0777 0 0
slink /bin/sleep busybox 0777 0 0
slink /bin/sysctl busybox 0777 0 0
file /init ${INIT_SCRIPT} 0755 0 0
EOF

build_rootless_initramfs "$WORKDIR" "$CPIO_MANIFEST" "$INITRD_IMG"

echo "[+] Running QEMU ARM64 boot smoke test (timeout 120s, -nic none, rootless initramfs)..."
set +e
timeout 120s qemu-system-aarch64 \
  -M virt,gic-version=3 \
  -accel tcg,thread=multi \
  -cpu max,pauth-impdef=on \
  -smp 2 \
  -m 512M \
  -nic none \
  -nographic \
  -no-reboot \
  -kernel "$IMAGE" \
  -initrd "$INITRD_IMG" \
  -append "console=ttyAMA0 earlycon rdinit=/init panic=-1" \
  > "$LOG_OUT" 2>&1
QEMU_RC=$?
set -e

rm -rf "$QEMU_DIR"

# Strip serial CRLF before parsing
tr -d '\r' < "$LOG_OUT" > "${LOG_OUT}.clean" && mv -f "${LOG_OUT}.clean" "$LOG_OUT"

echo "=== QEMU Boot Smoke Test Summary (rc=${QEMU_RC}) ==="
tail -n 50 "$LOG_OUT"

FAIL=0
if ! grep -Fq 'NEZHA_QEMU_BOOT_OK' "$LOG_OUT"; then
  echo "[ERROR] QEMU smoke test FAILED: NEZHA_QEMU_BOOT_OK marker not found!" >&2
  FAIL=1
fi

for expected_kv in \
  'DEFAULT_QDISC=fq' \
  'TCP_MTU_PROBING=1' \
  'TCP_SLOW_START_AFTER_IDLE=0' \
  'TCP_KEEPALIVE_TIME=240' \
  'TCP_KEEPALIVE_INTVL=30' \
  'TCP_KEEPALIVE_PROBES=4' \
  'TCP_ECN=2' \
  'TCP_FASTOPEN=3' \
  'RMEM_MAX=16777216' \
  'WMEM_MAX=8388608' \
  'NETDEV_MAX_BACKLOG=4096' \
  'NETDEV_BUDGET=600'; do
  if ! grep -Fxq "$expected_kv" "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: expected '${expected_kv}' missing in boot output!" >&2
    FAIL=1
  fi
done

if ! grep -Eq '^TCP_RMEM=4096 262144 [0-9]+$' "$LOG_OUT"; then
  echo "[ERROR] QEMU smoke test FAILED: expected TCP_RMEM='4096 262144 <max>' missing in boot output!" >&2
  FAIL=1
fi
if ! grep -Eq '^TCP_WMEM=4096 65536 [0-9]+$' "$LOG_OUT"; then
  echo "[ERROR] QEMU smoke test FAILED: expected TCP_WMEM='4096 65536 <max>' missing in boot output!" >&2
  FAIL=1
fi

LRU_VAL="$(sed -n 's/^LRU_GEN_ENABLED=//p' "$LOG_OUT" | tail -n 1)"
if [[ -z "$LRU_VAL" || "$LRU_VAL" == "n/a" || "$LRU_VAL" == "0" || "$LRU_VAL" =~ ^0[xX]0+$ ]]; then
  echo "[ERROR] QEMU smoke test FAILED: MGLRU (LRU_GEN_ENABLED='${LRU_VAL:-missing}') is not active!" >&2
  FAIL=1
fi

if [[ "$RCU_LAZY_EFFECTIVE" == "true" ]]; then
  if ! grep -Fxq 'RCU_LAZY_PARAM=Y' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: RCU_LAZY_EFFECTIVE=true but /sys/module/rcutree/parameters/enable_rcu_lazy is not 'Y'!" >&2
    FAIL=1
  fi
fi

for algo in cubic bbr westwood; do
  if ! grep -Eq "^TCP_CONG_AVAIL=.*\b${algo}\b" "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: native TCP algorithm '${algo}' missing from tcp_available_congestion_control!" >&2
    FAIL=1
  fi
done

if [[ "$BBRV3_ENABLE" == "true" ]]; then
  if ! grep -Fxq 'TCP_CONG_CUR=bbr3' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: boot default tcp_congestion_control is not 'bbr3' when BBRV3_ENABLE=true!" >&2
    FAIL=1
  fi
  if ! grep -Eq '^TCP_CONG_AVAIL=.*\bbbr3\b' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: BBRV3_ENABLE=true but 'bbr3' missing from tcp_available_congestion_control!" >&2
    FAIL=1
  fi
  if ! grep -Fxq 'TCP_CONG_FALLBACK_SWITCH=bbr' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: failed switching tcp_congestion_control from 'bbr3' to 'bbr'!" >&2
    FAIL=1
  fi
  if ! grep -Fxq 'TCP_CONG_BBR3_RESTORE=bbr3' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: failed restoring tcp_congestion_control back to 'bbr3'!" >&2
    FAIL=1
  fi
  if ! grep -Fxq 'BBR3_PARAM_BETA=179' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: /sys/module/tcp_bbr3/parameters/bbr3_beta did not read default 179!" >&2
    FAIL=1
  fi
  if ! grep -Fxq 'BBR3_PARAM_BETA_WR=180' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: writing 180 to /sys/module/tcp_bbr3/parameters/bbr3_beta did not stick!" >&2
    FAIL=1
  fi
  if ! grep -Fxq 'BBR3_PARAM_BETA_RESTORE=179' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: failed restoring /sys/module/tcp_bbr3/parameters/bbr3_beta back to 179!" >&2
    FAIL=1
  fi
else
  if ! grep -Fxq 'TCP_CONG_CUR=bbr' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: boot default tcp_congestion_control is not 'bbr' when BBRV3_ENABLE=false!" >&2
    FAIL=1
  fi
  if grep -Eq '^TCP_CONG_AVAIL=.*\bbbr3\b' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: 'bbr3' unexpectedly present when BBRV3_ENABLE=false!" >&2
    FAIL=1
  fi
fi

if [[ "$ADIOS_EFFECTIVE" == "true" ]]; then
  if ! grep -Fq 'io scheduler adios registered' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: ADIOS_EFFECTIVE=true but 'io scheduler adios registered' not found in boot log!" >&2
    FAIL=1
  fi
else
  if grep -Fq 'io scheduler adios registered' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: ADIOS unexpectedly registered when ADIOS_EFFECTIVE=false!" >&2
    FAIL=1
  fi
fi

# Scope Panic/Oops/BUG/Call trace checks strictly before NEZHA_QEMU_SMOKE_END
BOOT_PHASE_LOG="$(sed '/=== NEZHA_QEMU_SMOKE_END ===/q' "$LOG_OUT")"
if grep -Eq 'Kernel panic|Internal error: Oops|Unable to handle kernel|BUG:|Call trace:' <<<"$BOOT_PHASE_LOG"; then
  echo "[ERROR] QEMU smoke test FAILED: kernel panic/Oops/BUG/Call trace detected before SMOKE_END!" >&2
  grep -En 'Kernel panic|Internal error: Oops|Unable to handle kernel|BUG:|Call trace:' <<<"$BOOT_PHASE_LOG" >&2
  FAIL=1
fi

if (( FAIL != 0 )); then
  echo "[ERROR] Blocking release due to QEMU ARM64 boot smoke test failure. Full log: ${LOG_OUT}" >&2
  exit 1
fi

echo "[+] QEMU ARM64 boot smoke test PASSED cleanly."
