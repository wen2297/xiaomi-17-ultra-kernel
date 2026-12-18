#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner v2.2.0 — Service Launcher + Layer 4 Bootloop Watchdog
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
GUARD_FILE="$CFG_DIR/boot_guard"
PID_FILE="$CFG_DIR/daemon.pid"
CHILD_PIDS_FILE="$CFG_DIR/child.pids"

mkdir -p "$CFG_DIR"

# Wait for Android boot completion plus 25s vendor post-boot settle window
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done
sleep 25

# Layer 4 Anti-Brick Watchdog:
# If 2 consecutive boots fail to stay alive for 60s, auto-disable module and abort.
FAIL_CNT=0
if [ -f "$GUARD_FILE" ]; then
    RAW_CNT="$(tr -dc '0-9' < "$GUARD_FILE" 2>/dev/null)"
    [ -n "$RAW_CNT" ] && FAIL_CNT="$RAW_CNT"
fi

if [ "$FAIL_CNT" -ge 2 ]; then
    touch "$MODDIR/disable"
    printf 'boot_guard_tripped=1\nfail_count=%s\n' "$FAIL_CNT" > "$CFG_DIR/status.log"
    exit 0
fi

NEXT_CNT=$((FAIL_CNT + 1))
printf '%s\n' "$NEXT_CNT" > "$GUARD_FILE"

# Clean up any stale daemon AND its child processes (logcat / heartbeat)
if [ -f "$CHILD_PIDS_FILE" ]; then
    while IFS= read -r cpid; do
        [ -n "$cpid" ] && kill "$cpid" 2>/dev/null || true
    done < "$CHILD_PIDS_FILE"
    rm -f "$CHILD_PIDS_FILE"
fi
if [ -f "$PID_FILE" ]; then
    OLD_PID="$(cat "$PID_FILE" 2>/dev/null)"
    [ -n "$OLD_PID" ] && kill "$OLD_PID" 2>/dev/null || true
    rm -f "$PID_FILE"
fi

# Start FIFO event-driven NezhaTuner v2.2.0 daemon
nohup /system/bin/sh "$MODDIR/nezha-tunerd.sh" >/dev/null 2>&1 &

# Background 60-second stability confirmation clears boot_guard counter
(
    sleep 60
    printf '0\n' > "$GUARD_FILE"
) >/dev/null 2>&1 &
