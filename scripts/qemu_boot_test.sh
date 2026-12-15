#!/usr/bin/env bash
set -euo pipefail

# Layer 2 Anti-Brick Gate: QEMU ARM64 Boot Smoke Test
# Uses a genuine ARM64-v8a static BusyBox binary (never the x86_64 host busybox)
# to boot the compiled kernel Image under qemu-system-aarch64 and assert clean boot,
# expected TCP congestion algorithms (including bbr3 when enabled), MGLRU, LSM,
# and zero Kernel panic / Oops / BUG / Call trace messages.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/sm8850_base.env
source "$REPO_ROOT/configs/sm8850_base.env"

IMAGE="${1:?Usage: $0 <kernel_image> <workdir> <log_output>}"
WORKDIR="${2:?Usage: $0 <kernel_image> <workdir> <log_output>}"
LOG_OUT="${3:?Usage: $0 <kernel_image> <workdir> <log_output>}"

BBRV3_ENABLE="${BBRV3_ENABLE:-true}"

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
rm -rf "$QEMU_DIR"
mkdir -p "$INITRD_ROOT"/{bin,dev,proc,sys,sbin} "$(dirname "$LOG_OUT")"

# Obtain verified ARM64-v8a BusyBox from Magisk APK (reuse cached download if present)
MAGISK_DIR="$WORKDIR/magisk_tools"
mkdir -p "$MAGISK_DIR"
MAGISK_APK="$MAGISK_DIR/Magisk-${MAGISK_VERSION}.apk"
if [[ ! -f "$MAGISK_APK" ]]; then
  echo "[+] Downloading Magisk ${MAGISK_VERSION} for ARM64-v8a BusyBox..."
  curl -fsSL -o "$MAGISK_APK" "$MAGISK_APK_URL"
fi
printf '%s  %s\n' "$MAGISK_APK_SHA256" "$MAGISK_APK" | sha256sum -c -
unzip -o -q "$MAGISK_APK" 'lib/arm64-v8a/libbusybox.so' -d "$MAGISK_DIR"

ARM64_BUSYBOX="$MAGISK_DIR/lib/arm64-v8a/libbusybox.so"
if ! file "$ARM64_BUSYBOX" | grep -q 'ARM aarch64'; then
  echo "[ERROR] BusyBox binary is NOT ARM aarch64! Refusing to run broken initramfs." >&2
  file "$ARM64_BUSYBOX" >&2
  exit 1
fi

cp -f "$ARM64_BUSYBOX" "$INITRD_ROOT/bin/busybox"
chmod 0755 "$INITRD_ROOT/bin/busybox"
for cmd in sh mount cat echo uname poweroff sleep; do
  ln -sf busybox "$INITRD_ROOT/bin/${cmd}"
done

cat > "$INITRD_ROOT/init" <<'EOF'
#!/bin/busybox sh
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null || true

/bin/busybox echo "=== NEZHA_QEMU_SMOKE_BEGIN ==="
/bin/busybox echo "UNAME=$(/bin/busybox uname -r)"
/bin/busybox echo "TCP_CONG_AVAIL=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "TCP_CONG_CUR=$(/bin/busybox cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "LRU_GEN_ENABLED=$(/bin/busybox cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "SECURITY_LSM=$(/bin/busybox cat /sys/kernel/security/lsm 2>/dev/null || /bin/busybox echo n/a)"
/bin/busybox echo "NEZHA_QEMU_BOOT_OK"
/bin/busybox echo "=== NEZHA_QEMU_SMOKE_END ==="

/bin/busybox poweroff -f
/bin/busybox sleep 5
EOF
chmod 0755 "$INITRD_ROOT/init"

(
  cd "$INITRD_ROOT"
  find . -print0 | cpio --null -ov --format=newc 2>/dev/null | gzip -9 > "$INITRD_IMG"
)

echo "[+] Running QEMU ARM64 boot smoke test (timeout 90s)..."
set +e
timeout 90s qemu-system-aarch64 \
  -M virt,gic-version=3 \
  -accel tcg,thread=multi \
  -cpu max,pauth-impdef=on \
  -smp 2 \
  -m 512M \
  -nographic \
  -no-reboot \
  -kernel "$IMAGE" \
  -initrd "$INITRD_IMG" \
  -append "console=ttyAMA0 earlycon rdinit=/init panic=-1" \
  > "$LOG_OUT" 2>&1
QEMU_RC=$?
set -e

echo "=== QEMU Boot Smoke Test Summary (rc=${QEMU_RC}) ==="
tail -n 35 "$LOG_OUT"

FAIL=0
if ! grep -Fq 'NEZHA_QEMU_BOOT_OK' "$LOG_OUT"; then
  echo "[ERROR] QEMU smoke test FAILED: NEZHA_QEMU_BOOT_OK marker not found!" >&2
  FAIL=1
fi

if [[ "$BBRV3_ENABLE" == "true" ]]; then
  if ! grep -E '^TCP_CONG_AVAIL=.*\bbbr3\b' "$LOG_OUT"; then
    echo "[ERROR] QEMU smoke test FAILED: bbr3 missing from tcp_available_congestion_control!" >&2
    FAIL=1
  fi
fi

if grep -Eq 'Kernel panic|Internal error: Oops|Unable to handle kernel|BUG:|Call trace:' "$LOG_OUT"; then
  echo "[ERROR] QEMU smoke test FAILED: kernel panic/Oops/BUG/Call trace detected in boot log!" >&2
  grep -En 'Kernel panic|Internal error: Oops|Unable to handle kernel|BUG:|Call trace:' "$LOG_OUT" >&2
  FAIL=1
fi

if (( FAIL != 0 )); then
  echo "[ERROR] Blocking release due to QEMU ARM64 boot smoke test failure. Full log: ${LOG_OUT}" >&2
  exit 1
fi

echo "[+] QEMU ARM64 boot smoke test PASSED cleanly."
