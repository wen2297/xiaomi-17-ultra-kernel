#!/system/bin/sh
SKIPUNZIP=0

CFG_DIR="/data/adb/nezha_tuner"
mkdir -p "$CFG_DIR"

ui_print "=============================================="
ui_print " Nezha SM8850 Adaptive Tuner v1.1.0"
ui_print " Xiaomi 17 Ultra (nezha / HyperOS 4 / KSU)"
ui_print " 影音極致省電 + 日常流暢省電 + 遊戲高採樣低延遲"
ui_print "=============================================="

if [ ! -f "$CFG_DIR/games.list" ]; then
    cp -f "$MODPATH/games.list" "$CFG_DIR/games.list"
    ui_print "- 已初始化遊戲清單: $CFG_DIR/games.list"
else
    ui_print "- 保留既有遊戲清單: $CFG_DIR/games.list"
fi

if [ ! -f "$CFG_DIR/videos.list" ]; then
    cp -f "$MODPATH/videos.list" "$CFG_DIR/videos.list"
    ui_print "- 已初始化影音清單: $CFG_DIR/videos.list"
else
    ui_print "- 保留既有影音清單: $CFG_DIR/videos.list"
fi

if [ ! -f "$CFG_DIR/mode" ]; then
    echo "auto" > "$CFG_DIR/mode"
    ui_print "- 預設運作模式: auto（自動切換 影音省電 / 日常省電 / 遊戲模式）"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/nezha-tunerd.sh" 0 0 0755
[ -f "$MODPATH/bin/nezha_touchctl" ] && set_perm "$MODPATH/bin/nezha_touchctl" 0 0 0755

ui_print "- 安裝完成！重開機後自動啟用（可在 KernelSU Manager 點擊 Action 一鍵切換並檢視即時觸控與網路狀態）"
