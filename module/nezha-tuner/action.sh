#!/system/bin/sh
# One-tap mode cycle in KernelSU Manager: auto -> game -> weak_signal -> crowded -> daily -> auto
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
CFG_FILE="$CFG_DIR/config.env"
STATUS_FILE="$CFG_DIR/status.log"
FIFO_PATH="$CFG_DIR/events.fifo"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
CUR="auto"
if [ -f "$CFG_FILE" ]; then
    CUR="$(sed -n 's/^MODE=//p' "$CFG_FILE" | head -n 1 | tr -d ' \r\n')"
fi

BBR_LABEL="BBR/BBRv3"
if [ -f "$STATUS_FILE" ]; then
    _bbr="$(sed -n 's/^bbr_algo=//p' "$STATUS_FILE" | head -n 1 | tr -d ' \r\n')"
    [ -n "$_bbr" ] && BBR_LABEL="$(printf '%s' "$_bbr" | tr '[:lower:]' '[:upper:]')"
fi

case "$CUR" in
    auto|"")     NEXT="game"        ; LABEL="強制遊戲模式（300Hz 觸控 + ${BBR_LABEL}/FQ + RFS）" ;;
    game)        NEXT="weak_signal" ; LABEL="弱訊號救援檔（Westwood + FQ_CODEL，捷運/地下室專用）" ;;
    weak_signal) NEXT="crowded"     ; LABEL="擁擠基地台救援檔（${BBR_LABEL} + CAKE，人潮/跨年/演唱會專用）" ;;
    crowded)     NEXT="daily"       ; LABEL="強制日常省電平衡模式（CUBIC + FQ_CODEL + 原廠 ADPF）" ;;
    *)           NEXT="auto"        ; LABEL="事件驅動智慧自動模式（FIFO 事件即時感知）" ;;
esac

if [ -f "$CFG_FILE" ] && grep -q '^MODE=' "$CFG_FILE"; then
    sed -i "s/^MODE=.*/MODE=${NEXT}/" "$CFG_FILE"
else
    printf 'MODE=%s\n' "$NEXT" >> "$CFG_FILE"
fi

# Non-blocking FIFO wake-up so daemon reloads within 100ms without ever hanging
if [ -p "$FIFO_PATH" ]; then
    timeout 1 sh -c 'printf "RELOAD\n" > "$1"' _ "$FIFO_PATH" 2>/dev/null || true
fi

echo "=============================================="
echo " Nezha SM8850 Adaptive Tuner v2.2.0"
echo " 模式已切換為: $NEXT"
echo " 說明: $LABEL"
echo "=============================================="
echo "（可於 KernelSU Manager 開啟 WebUI 面板微調全部開關）"
sleep 1
if [ -f "$STATUS_FILE" ]; then
    echo ""
    echo "--- 即時狀態儀表 ---"
    cat "$STATUS_FILE"
fi
if [ -x "$TOUCHCTL" ]; then
    echo ""
    echo "--- nezha-w-oss 觸控硬體暫存器 ---"
    "$TOUCHCTL" status 2>/dev/null || echo "touchctl: unavailable"
fi
