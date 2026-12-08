#!/system/bin/sh
# One-tap mode cycle in KernelSU Manager: auto -> game -> daily -> video -> auto
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
MODE_FILE="$CFG_DIR/mode"
STATUS_FILE="$CFG_DIR/status.log"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
CUR="$(cat "$MODE_FILE" 2>/dev/null | tr -d ' \r\n')"

case "$CUR" in
    auto|"") NEXT="game"  ; LABEL="強制遊戲模式（高採樣率 + 跟手性 + BBR/FQ 即時佇列）" ;;
    game)    NEXT="daily" ; LABEL="強制日常省電模式（滑 App 120Hz 流暢 + Prime 休眠）" ;;
    daily)   NEXT="video" ; LABEL="強制影音極致省電模式（看影片關 input_boost + 嚴控功耗）" ;;
    *)       NEXT="auto"  ; LABEL="智慧自動模式（自動識別遊戲 / 影音 / 日常 App）" ;;
esac

echo "$NEXT" > "$MODE_FILE"

echo "=============================================="
echo " Nezha SM8850 Adaptive Tuner v1.1.0"
echo " 模式已切換為: $NEXT"
echo " 說明: $LABEL"
echo "=============================================="
echo "（約 4-6 秒內生效；清單位於 $CFG_DIR/games.list 與 videos.list）"
sleep 5
if [ -f "$STATUS_FILE" ]; then
    echo ""
    echo "--- 目前核心與網路即時狀態 ---"
    cat "$STATUS_FILE"
fi
if [ -x "$TOUCHCTL" ]; then
    echo ""
    echo "--- 小米 SM8850 觸控硬體暫存器狀態 ---"
    "$TOUCHCTL" status 2>/dev/null || echo "touchctl: unavailable"
fi
