#!/system/bin/sh
# Cleanly restore daily defaults + hand charging back to the stock voter on uninstall
MODDIR="${0%/*}"
[ -x "$MODDIR/bin/nezha_touchctl" ] && "$MODDIR/bin/nezha_touchctl" daily >/dev/null 2>&1 || true

# Xiaomi Surge MCA voter release (string protocol, no chmod)
MCA_DIR="/sys/class/xm_power/charger/charge_interface"
[ -w "$MCA_DIR/charge_enable" ] && printf 'nezha all 1' > "$MCA_DIR/charge_enable" 2>/dev/null
[ -w "$MCA_DIR/input_suspend" ] && printf 'nezha all 0' > "$MCA_DIR/input_suspend" 2>/dev/null
# Legacy nodes
for n in /sys/class/qcom-battery/input_suspend /sys/class/power_supply/battery/input_suspend /sys/class/power_supply/usb/input_suspend; do
    [ -w "$n" ] && printf '0\n' > "$n" 2>/dev/null
done
[ -w /sys/class/power_supply/battery/charge_control_limit ] && printf '0\n' > /sys/class/power_supply/battery/charge_control_limit 2>/dev/null
dumpsys deviceidle whitelist -jp.naver.line.android >/dev/null 2>&1 || true

rm -rf /data/adb/nezha_tuner/status.log /data/adb/nezha_tuner/daemon.pid
exit 0
