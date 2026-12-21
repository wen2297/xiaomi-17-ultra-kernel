#!/system/bin/sh
# shellcheck disable=SC2034
SKIPUNZIP=0

CFG_DIR="/data/adb/nezha_tuner"
mkdir -p "$CFG_DIR"

ui_print "=============================================="
ui_print " Nezha SM8850 Adaptive Tuner v2.3.0"
ui_print " 輕量級一次性套用架構 + WebUI（零背景輪詢）"
ui_print " 觸控 / mi_disp 手動顯示 / 變焦環 / BBRv3+fq / ADIOS / ZRAM"
ui_print "=============================================="

if [ ! -f "$CFG_DIR/config.env" ]; then
    cat > "$CFG_DIR/config.env" <<'EOF'
TOUCH_RATE=auto
TOUCH_WET=0
TOUCH_EDGE=1
DISP_HBM=0
DISP_CABC=0
DISP_DC=0
FOCUS_RING_MODE=off
RING_CAMERA_RELEASE=1
DAILY_NET_PROFILE=bbr3_fq
CHT_TUNE=1
IO_SCHED_ADIOS=1
ZRAM_ALGO=lz4
EOF
    ui_print "- 已初始化統一設定檔 (12 鍵): $CFG_DIR/config.env"
fi

# Upgrade path: ensure all 12 v2.3.0 keys exist in config.env
for kv in \
    TOUCH_RATE=auto \
    TOUCH_WET=0 \
    TOUCH_EDGE=1 \
    DISP_HBM=0 \
    DISP_CABC=0 \
    DISP_DC=0 \
    FOCUS_RING_MODE=off \
    RING_CAMERA_RELEASE=1 \
    DAILY_NET_PROFILE=bbr3_fq \
    CHT_TUNE=1 \
    IO_SCHED_ADIOS=1 \
    ZRAM_ALGO=lz4; do
    if ! grep -q "^${kv%%=*}=" "$CFG_DIR/config.env" 2>/dev/null; then
        printf '%s\n' "$kv" >> "$CFG_DIR/config.env"
    fi
done

# One-shot release of any legacy Xiaomi Surge MCA charge voter (no chmod, blacklist untouched)
MCA_DIR="/sys/class/xm_power/charger/charge_interface"
[ -w "$MCA_DIR/charge_enable" ] && printf 'nezha all 1\n' > "$MCA_DIR/charge_enable" 2>/dev/null || true
[ -w "$MCA_DIR/input_suspend" ] && printf 'nezha all 0\n' > "$MCA_DIR/input_suspend" 2>/dev/null || true

# One-shot cleanup of legacy LINE Doze whitelist if previously added by v2.2
if [ -f "$CFG_DIR/line_doze_added" ]; then
    dumpsys deviceidle whitelist -jp.naver.line.android >/dev/null 2>&1 || true
    rm -f "$CFG_DIR/line_doze_added"
fi

# Reset boot_guard cleanly on fresh install/upgrade
printf '0\n' > "$CFG_DIR/boot_guard"

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/nezha-tunerd.sh" 0 0 0755
[ -f "$MODPATH/bin/nezha_touchctl" ] && set_perm "$MODPATH/bin/nezha_touchctl" 0 0 0755

ui_print "- 安裝完成！重開機後自動一次性套用（可在 KernelSU Manager 開啟 WebUI 或點擊 Action）"
