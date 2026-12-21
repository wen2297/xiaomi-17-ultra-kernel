#!/system/bin/sh
# Cleanly stop focus-ring watcher, restore I/O sched & net defaults, release legacy MCA voter, and clean state files
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
DOZE_FLAG_FILE="$CFG_DIR/line_doze_added"

# 1. Stop watcher and restore orig_io_sched + orig_net.env
if [ -x "$MODDIR/nezha-tunerd.sh" ] || [ -f "$MODDIR/nezha-tunerd.sh" ]; then
    /system/bin/sh "$MODDIR/nezha-tunerd.sh" --stop >/dev/null 2>&1 || true
fi

# 2. Restore touch defaults
[ -x "$MODDIR/bin/nezha_touchctl" ] && "$MODDIR/bin/nezha_touchctl" daily >/dev/null 2>&1 || true

# 3. Release legacy Xiaomi Surge MCA voter (string protocol with trailing newline, no chmod)
MCA_DIR="/sys/class/xm_power/charger/charge_interface"
[ -w "$MCA_DIR/charge_enable" ] && printf 'nezha all 1\n' > "$MCA_DIR/charge_enable" 2>/dev/null || true
[ -w "$MCA_DIR/input_suspend" ] && printf 'nezha all 0\n' > "$MCA_DIR/input_suspend" 2>/dev/null || true
for n in /sys/class/qcom-battery/input_suspend /sys/class/power_supply/battery/input_suspend /sys/class/power_supply/usb/input_suspend; do
    [ -w "$n" ] && printf '0\n' > "$n" 2>/dev/null || true
done
[ -w /sys/class/power_supply/battery/charge_control_limit ] && printf '0\n' > /sys/class/power_supply/battery/charge_control_limit 2>/dev/null || true

# 4. Remove LINE from Doze whitelist ONLY if previously added by this module
if [ -f "$DOZE_FLAG_FILE" ]; then
    dumpsys deviceidle whitelist -jp.naver.line.android >/dev/null 2>&1 || true
fi

# 5. Remove runtime/backup state files
rm -f "$CFG_DIR/status.log" "$CFG_DIR/status.log.tmp" \
      "$CFG_DIR/daemon.pid" "$CFG_DIR/ring.pid" "$CFG_DIR/ring_cam.pid" "$CFG_DIR/ring_paused" \
      "$CFG_DIR/child.pids" "$CFG_DIR/events.fifo" "$CFG_DIR/boot_guard" \
      "$CFG_DIR/orig_io_sched" "$CFG_DIR/orig_net.env" "$CFG_DIR/disp_state.env" \
      "$DOZE_FLAG_FILE" "$CFG_DIR/zram_init.log"
exit 0
