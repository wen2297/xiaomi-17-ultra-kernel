#!/system/bin/sh
# One-tap mode cycle in KernelSU Manager: auto -> game -> tw_eco -> daily -> video -> auto
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
MODE_FILE="$CFG_DIR/mode"
STATUS_FILE="$CFG_DIR/status.log"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
CUR="$(cat "$MODE_FILE" 2>/dev/null | tr -d ' \r\n')"

case "$CUR" in
    auto|"") NEXT="game"   ; LABEL="強制遊戲模式（高採樣率 + 跟手性 + BBR/FQ 即時佇列）" ;;
    game)    NEXT="tw_eco" ; LABEL="強制台灣 App 省電模式（LINE/蝦皮/IG/Threads 120Hz 省電低溫）" ;;
    tw_eco)  NEXT="daily"  ; LABEL="強制日常平衡模式（一般 App 流暢 + Prime 休眠）" ;;
    daily)   NEXT="video"  ; LABEL="強制影音極致省電模式（YouTube/Hami/動畫瘋 關 input_boost）" ;;
    *)       NEXT="auto"   ; LABEL="智慧自動模式（自動識別 遊戲 / 影音 / 台灣 App / 日常）" ;;
esac

echo "$NEXT" > "$MODE_FILE"

echo "=============================================="
echo " Nezha SM8850 Adaptive Tuner v1.3.0 (Wi-Fi + CHT 4G)"
echo " 模式已切換為: $NEXT"
echo " 說明: $LABEL"
echo "=============================================="
echo "（約 4-6 秒內生效；清單位於 $CFG_DIR/*.list）"
sleep 5
if [ -f "$STATUS_FILE" ]; then
    echo ""
    echo "--- 核心、中華電信網路與排程即時狀態 ---"
    cat "$STATUS_FILE"
fi
if [ -x "$TOUCHCTL" ]; then
    echo ""
    echo "--- 小米 SM8850 觸控硬體暫存器狀態 ---"
    "$TOUCHCTL" status 2>/dev/null || echo "touchctl: unavailable"
fi
