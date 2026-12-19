#!/usr/bin/env bash
set -euo pipefail

# Layer 2 Anti-Brick Gate: QEMU ARM64 Boot Smoke Test (with --preflight mode)
# Modes:
#   1) scripts/qemu_boot_test.sh --preflight <workdir>
#      Fast (<5s) pre-compile check: verifies qemu-system-aarch64, ARM64 static BusyBox,
#      and QEMU virt machine/ROM flags (-nic none) before spending time on `make Image`.
#   2) scripts/qemu_boot_test.sh <kernel_image> <workdir> <log_output>
#      Full ARM64 boot smoke test with /dev/console & /dev/null in initramfs,
#      CRLF stripping, 120s timeout (TCG + MTE/KASAN), and native TCP + zero panic assertions.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

BBRV3_ENABLE="${BBRV3_ENABLE:-false}"
case "$BBRV3_ENABLE" in
  true|false) ;;
  *)
    echo "[ERROR] Invalid BBRV3_ENABLE='${BBRV3_ENABLE}' (expected 'true' or 'false')." >&2
    exit 1
    ;;
esac

prepare_arm64_busybox() {
  local workdir="$1"
  local magisk_dir="$workdir/magisk_tools"
  local magisk_apk="$magisk_dir/Magisk-${MAGISK_VERSION}.apk"
  mkdir -p "$magisk_dir"

  if [[ ! -f "$magisk_apk" ]]; then
    echo "[+] Downloading Magisk ${MAGISK_VERSION} for ARM64-v8a static BusyBox..."
    curl -fsSL --retry 3 --connect-timeout 10 -o "$magisk_apk" "$MAGISK_APK_URL"
  fi
  printf '%s  %s\n' "$MAGISK_APK_SHA256" "$magisk_apk" | sha256sum -c -
  unzip -o -q "$magisk_apk" 'lib/arm64-v8a/libbusybox.so' -d "$magisk_dir"

  ARM64_BUSYBOX="$magisk_dir/lib/arm64-v8a/libbusybox.so"
  local bb_file_info bb_phdrs
  bb_file_info="$(file "$ARM64_BUSYBOX")"
  if ! grep -q 'ARM aarch64' <<<"$bb_file_info"; then
    echo "[ERROR] BusyBox binary is NOT ARM aarch64! Refusing to run broken initramfs." >&2
    echo "$bb_file_info" >&2
    exit 1
  fi
  bb_phdrs="$(readelf -l "$ARM64_BUSYBOX" 2>/dev/null || true)"
  if grep -q 'INTERP' <<<"$bb_phdrs"; then
    echo "[ERROR] BusyBox binary is dynamically linked (PT_INTERP found); static ARM64 binary required!" >&2
    echo "$bb_phdrs" >&2
    exit 1
  fi
  echo "    -> Verified static ARM64-v8a BusyBox: $ARM64_BUSYBOX"
}

run_qemu_preflight() {
  local workdir="$1"
  echo "[+] [Pre-Flight] Verifying QEMU ARM64 environment & static BusyBox..."

  if ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
    echo "[ERROR] qemu-system-aarch64 is not installed!" >&2
    exit 1
  fi

  prepare_arm64_busybox "$workdir"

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
INITRD_ROOT="$QEMU_DIR/initrd_root"
INITRD_IMG="$QEMU_DIR/initramfs.cpio.gz"

cleanup_qemu_dir() {
  sudo rm -rf "$INITRD_ROOT" 2>/dev/null || rm -rf "$INITRD_ROOT" 2>/dev/null || true
}
trap cleanup_qemu_dir EXIT

cleanup_qemu_dir
rm -rf "$QEMU_DIR"
mkdir -p "$INITRD_ROOT"/{bin,dev,proc,sys,sbin} "$(dirname "$LOG_OUT")"

prepare_arm64_busybox "$WORKDIR"

# Create essential device nodes so early kernel/init stdout reaches ttyAMA0 reliably
sudo mknod -m 600 "$INITRD_ROOT/dev/console" c 5 1
sudo mknod -m 666 "$INITRD_ROOT/dev/null" c 1 3

cp -f "$ARM64_BUSYBOX" "$INITRD_ROOT/bin/busybox"
chmod 0755 "$INITRD_ROOT/bin/busybox"
for cmd in sh mount cat echo uname sleep sysctl; do
  ln -sf busybox "$INITRD_ROOT/bin/${cmd}"
done

printf '#!/bin/busybox sh\nBBRV3_ENABLE="%s"\n' "$BBRV3_ENABLE" > "$INITRD_ROOT/init"
cat >> "$INITRD_ROOT/init" <<'EOF'
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
/bin/busybox mount -t securityfs securityfs /sys/kernel/security 2>/dev/null || true

/bin/busybox echo "=== NEZHA_QEMU_SMOKE_BEGIN ==="
/bin/busybox echo "UNAME=$(/bin/busybox uname -r)"
/bin/busybox echo "TCP_CONG_AVAIL=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_CONG_CUR=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "LRU_GEN_ENABLED=$(/bin/busybox cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "SECURITY_LSM=$(/bin/busybox cat /sys/kernel/security/lsm 2>/dev/null || /bin/busybox echo n/a)"
if [ "$BBRV3_ENABLE" = "true" ]; then
  if /bin/busybox sysctl -w net.ipv4.tcp_congestion_control=bbr3 >/dev/null 2>&1; then
    /bin/busybox echo "BBR3_SWITCH_METHOD=sysctl"
  else
    /bin/busybox echo bbr3 > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || true
    /bin/busybox echo "BBR3_SWITCH_METHOD=procfs"
  fi
  /bin/busybox echo "TCP_CONG_BBR3_SWITCH=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
  if ! /bin/busybox sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1; then
    /bin/busybox echo cubic > /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || true
  fi
  /bin/busybox echo "TCP_CONG_BBR3_RESTORE=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
fi
/bin/busybox echo "NEZHA_QEMU_BOOT_OK"
/bin/busybox echo "=== NEZHA_QEMU_SMOKE_END ==="

/bin/busybox echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true
/bin/busybox echo o > /proc/sysrq-trigger 2>/dev/null || true
while true; do /bin/busybox sleep 60; done
EOF
chmod 0755 "$INITRD_ROOT/init"

(
  cd "$INITRD_ROOT"
  sudo find . -print0 | sudo cpio --null -ov --format=newc 2>/dev/null | gzip -9 > "$INITRD_IMG"
)
cleanup_qemu_dir

echo "[+] Running QEMU ARM64 boot smoke test (timeout 120s, -nic none)..."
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

# Strip serial CRLF before parsing
tr -d '\r' < "$LOG_OUT" > "${LOG_OUT}.clean" && mv -f "${LOG_OUT}.clean" "$LOG_OUT"

echo "=== QEMU Boot Smoke Test Summary (rc=${QEMU_RC}) ==="
tail -n 35 "$LOG_OUT"

FAIL=0
if ! grep -Fq 'NEZHA_QEMU_BOOT_OK' "$LOG_OUT"; then
  echo "[ERROR] QEMU smoke test FAILED: NEZHA_QEMU_BOOT_OK marker not found!" >&2
  FAIL=1
fi

if ! grep -Fxq 'TCP_CONG_CUR=cubic' "$LOG_OUT"; then
  echo "[ERROR] QEMU smoke test FAILED: boot default tcp_congestion_control is not 'cubic'!" >&2
  FAIL=1
fi

for algo in cubic bbr westwood; do
  if ! grep -Eq "^TCP_CONG_AVAIL=.*\b${algo}\b" "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: native TCP algorithm '${algo}' missing from tcp_available_congestion_control!" >&2
    FAIL=1
  fi
done

if [[ "$BBRV3_ENABLE" == "true" ]]; then
  if ! grep -Eq '^TCP_CONG_AVAIL=.*\bbbr3\b' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: BBRV3_ENABLE=true but 'bbr3' missing from tcp_available_congestion_control!" >&2
    FAIL=1
  fi
  if ! grep -Fxq 'TCP_CONG_BBR3_SWITCH=bbr3' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: failed switching tcp_congestion_control to 'bbr3'!" >&2
    FAIL=1
  fi
  if ! grep -Fxq 'TCP_CONG_BBR3_RESTORE=cubic' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: failed restoring tcp_congestion_control back to 'cubic'!" >&2
    FAIL=1
  fi
else
  if grep -Eq '^TCP_CONG_AVAIL=.*\bbbr3\b' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: 'bbr3' unexpectedly present when BBRV3_ENABLE=false!" >&2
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
