#!/system/bin/sh
# One-tap DAILY_NET_PROFILE cycle in KernelSU Manager: bbr3_fq -> cubic_fq_codel -> stock -> bbr3_fq
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
CFG_FILE="$CFG_DIR/config.env"
STATUS_FILE="$CFG_DIR/status.log"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

mkdir -p "$CFG_DIR"
CUR="bbr3_fq"
if [ -f "$CFG_FILE" ]; then
    CUR="$(sed -n 's/^DAILY_NET_PROFILE=//p' "$CFG_FILE" | head -n 1 | tr -d ' \r\n')"
fi

BBR_LABEL="BBR/BBRv3"
if [ -f "$STATUS_FILE" ]; then
    _bbr="$(sed -n 's/^bbr_algo=//p' "$STATUS_FILE" | head -n 1 | tr -d ' \r\n')"
    [ -n "$_bbr" ] && BBR_LABEL="$(printf '%s' "$_bbr" | tr '[:lower:]' '[:upper:]')"
fi

case "$CUR" in
    bbr3_fq|"")      NEXT="cubic_fq_codel" ; LABEL="保守日常檔（CUBIC + FQ_CODEL）" ;;
    cubic_fq_codel)  NEXT="stock"          ; LABEL="系統原廠預設（還原原始 TCP / qdisc）" ;;
    *)               NEXT="bbr3_fq"        ; LABEL="高速日常檔（${BBR_LABEL} + FQ）" ;;
esac

if [ -f "$CFG_FILE" ] && grep -q '^DAILY_NET_PROFILE=' "$CFG_FILE"; then
    sed -i "s/^DAILY_NET_PROFILE=.*/DAILY_NET_PROFILE=${NEXT}/" "$CFG_FILE"
else
    printf 'DAILY_NET_PROFILE=%s\n' "$NEXT" >> "$CFG_FILE"
fi

/system/bin/sh "$MODDIR/nezha-tunerd.sh" --apply >/dev/null 2>&1 || true

echo "=============================================="
echo " Nezha SM8850 Adaptive Tuner v2.3.0"
echo " DAILY_NET_PROFILE 已切換為: $NEXT"
echo " 說明: $LABEL"
echo "=============================================="
if [ -f "$STATUS_FILE" ]; then
    echo ""
    echo "--- 即時狀態摘要 ---"
    cat "$STATUS_FILE"
fi
if [ -x "$TOUCHCTL" ]; then
    echo ""
    echo "--- nezha-w-oss 觸控硬體暫存器 ---"
    "$TOUCHCTL" status 2>/dev/null || echo "touchctl: unavailable"
fi
