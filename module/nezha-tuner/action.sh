#!/system/bin/sh
# One-tap mode cycle in KernelSU-Next Manager: auto -> game -> daily -> auto
CFG_DIR="/data/adb/nezha_tuner"
MODE_FILE="$CFG_DIR/mode"
STATUS_FILE="$CFG_DIR/status.log"

mkdir -p "$CFG_DIR"
CUR="$(cat "$MODE_FILE" 2>/dev/null | tr -d ' \r\n')"

case "$CUR" in
    auto|"") NEXT="game"  ; LABEL="強制遊戲模式（高採樣率 + 跟手性 + BBR/FQ 低延遲網路）" ;;
    game)    NEXT="daily" ; LABEL="強制日常省電模式（看影片/滑App 省電低溫）" ;;
    *)       NEXT="auto"  ; LABEL="智慧自動模式（偵測 HyperOS 遊戲模式/遊戲清單自動切換）" ;;
esac

echo "$NEXT" > "$MODE_FILE"

echo "=============================================="
echo " Nezha SM8850 Adaptive Tuner"
echo " 模式已切換為: $NEXT"
echo " 說明: $LABEL"
echo "=============================================="
echo "（約 3 秒內生效；遊戲清單位於 $CFG_DIR/games.list）"
sleep 3
if [ -f "$STATUS_FILE" ]; then
    echo ""
    echo "--- 目前即時狀態 ---"
    cat "$STATUS_FILE"
fi
