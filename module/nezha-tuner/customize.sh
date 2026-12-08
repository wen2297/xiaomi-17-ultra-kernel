#!/system/bin/sh
SKIPUNZIP=0

CFG_DIR="/data/adb/nezha_tuner"
mkdir -p "$CFG_DIR"

ui_print "=============================================="
ui_print " Nezha SM8850 Adaptive Tuner v1.2.1 (TW/CHT 4G)"
ui_print " Xiaomi 17 Ultra (nezha / HyperOS 4 / KSU)"
ui_print " 台灣常用 App 省電 + 中華電信 4G LTE + 遊戲低延遲"
ui_print "=============================================="

for list in games.list videos.list tw_apps.list; do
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

if [ ! -f "$CFG_DIR/mode" ]; then
    echo "auto" > "$CFG_DIR/mode"
    ui_print "- 預設運作模式: auto（自動識別 遊戲 / 台灣影音 / 台灣日常 App / 一般 App）"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/nezha-tunerd.sh" 0 0 0755
[ -f "$MODPATH/bin/nezha_touchctl" ] && set_perm "$MODPATH/bin/nezha_touchctl" 0 0 0755

ui_print "- 安裝完成！重開機後自動啟用（可在 KernelSU Manager 點擊 Action 切換模式並查看即時狀態）"
