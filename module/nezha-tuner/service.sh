#!/system/bin/sh
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
mkdir -p "$CFG_DIR"

# Wait for Android boot completion and vendor post-boot initialization
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done
sleep 12

# Kill any stale daemon instance
if [ -f "$CFG_DIR/daemon.pid" ]; then
    OLD_PID="$(cat "$CFG_DIR/daemon.pid" 2>/dev/null)"
    [ -n "$OLD_PID" ] && kill "$OLD_PID" 2>/dev/null || true
fi

# Start adaptive dual-mode kernel tuner daemon
nohup /system/bin/sh "$MODDIR/nezha-tunerd.sh" >/dev/null 2>&1 &
