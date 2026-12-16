#!/system/bin/sh
# shellcheck disable=SC2034
SKIPUNZIP=0

CFG_DIR="/data/adb/nezha_tuner"
mkdir -p "$CFG_DIR"

ui_print "=============================================="
ui_print " Nezha SM8850 Adaptive Tuner v2.1.0"
ui_print " 事件驅動架構 + nezha-w-oss 硬體校準 + WebUI"
ui_print " BBRv3/RFS + 300Hz 觸控 + mi_disp + 熔斷看門狗"
ui_print "=============================================="

for list in games.list games_heavy.list videos.list tw_apps.list; do
    [ -f "$MODPATH/$list" ] || continue
    if [ ! -f "$CFG_DIR/$list" ]; then
        cp -f "$MODPATH/$list" "$CFG_DIR/$list"
        ui_print "- 已初始化清單: $CFG_DIR/$list"
    else
        added=0
        while IFS= read -r entry; do
            case "$entry" in
                ""|\#*) continue ;;
            esac
            if ! grep -Fxq "$entry" "$CFG_DIR/$list" 2>/dev/null; then
                printf '%s\n' "$entry" >> "$CFG_DIR/$list"
                added=$((added + 1))
            fi
        done < "$MODPATH/$list"
        ui_print "- 已保留並同步清單: $CFG_DIR/$list（新增 $added 項）"
    fi
done

if [ ! -f "$CFG_DIR/config.env" ]; then
    cat > "$CFG_DIR/config.env" <<'EOF'
MODE=auto
NET_RESCUE=auto
TOUCH_RATE=auto
TOUCH_WET=0
TOUCH_EDGE=1
DISP_HBM=0
DISP_CABC=0
DISP_DC=0
FOCUS_RING_MODE=off
CHARGE_LIMIT=0
CHARGE_BYPASS=0
EOF
    ui_print "- 已初始化統一設定檔: $CFG_DIR/config.env"
fi

# Reset boot_guard cleanly on fresh install/upgrade
printf '0\n' > "$CFG_DIR/boot_guard"

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/nezha-tunerd.sh" 0 0 0755
[ -f "$MODPATH/bin/nezha_touchctl" ] && set_perm "$MODPATH/bin/nezha_touchctl" 0 0 0755

ui_print "- 安裝完成！重開機後自動啟用（可在 KernelSU Manager 開啟 WebUI 面板或點擊 Action）"
