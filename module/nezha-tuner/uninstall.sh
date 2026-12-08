#!/system/bin/sh
# Cleanly restore daily defaults on uninstall
MODDIR="${0%/*}"
[ -x "$MODDIR/bin/nezha_touchctl" ] && "$MODDIR/bin/nezha_touchctl" daily >/dev/null 2>&1 || true
rm -rf /data/adb/nezha_tuner/status.log /data/adb/nezha_tuner/daemon.pid
