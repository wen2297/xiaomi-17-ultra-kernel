#!/system/bin/sh
SKIPUNZIP=0

CFG_DIR="/data/adb/nezha_tuner"
mkdir -p "$CFG_DIR"

ui_print "=============================================="
ui_print " Nezha SM8850 Adaptive Tuner v1.0.0"
ui_print " Xiaomi 17 Ultra (nezha / HyperOS 4)"
ui_print " 日常省電 + 遊戲模式高採樣/網路穩定/極致跟手"
ui_print "=============================================="

if [ ! -f "$CFG_DIR/games.list" ]; then
    cp -f "$MODPATH/games.list" "$CFG_DIR/games.list"
    ui_print "- 已初始化遊戲清單: $CFG_DIR/games.list"
else
    ui_print "- 保留既有遊戲清單: $CFG_DIR/games.list"
fi

if [ ! -f "$CFG_DIR/mode" ]; then
    echo "auto" > "$CFG_DIR/mode"
    ui_print "- 預設運作模式: auto（自動切換日常省電 / 遊戲模式）"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/nezha-tunerd.sh" 0 0 0755
[ -f "$MODPATH/bin/nezha_touchctl" ] && set_perm "$MODPATH/bin/nezha_touchctl" 0 0 0755

ui_print "- 安裝完成！重開機後自動啟用（亦可在 KernelSU-Next 點擊 Action 一鍵切換模式）"
