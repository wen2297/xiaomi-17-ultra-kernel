#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner v2.2.0 — Safe Early ZRAM Algorithm Selection (post-fs-data)
# Safety rules:
#   - NEVER run swapoff
#   - NEVER block, sleep, or loop during boot
#   - Only write comp_algorithm when zram0 exists and disksize == 0
#   - Always exit 0 and record outcome in /data/adb/nezha_tuner/zram_init.log

CFG_DIR="/data/adb/nezha_tuner"
CFG_FILE="$CFG_DIR/config.env"
LOG_FILE="$CFG_DIR/zram_init.log"
ZRAM_DISKSIZE="/sys/block/zram0/disksize"
ZRAM_COMP="/sys/block/zram0/comp_algorithm"

mkdir -p "$CFG_DIR" 2>/dev/null || exit 0

ZRAM_ALGO="lz4"
if [ -r "$CFG_FILE" ]; then
    while IFS='=' read -r k v || [ -n "$k" ]; do
        case "$k" in
            ""|\#*) continue ;;
            ZRAM_ALGO)
                v="${v%$(printf '\r')}"
                ZRAM_ALGO="$v"
                ;;
        esac
    done < "$CFG_FILE"
fi

log_result() {
    _res="$1"
    _avail="${2:-n/a}"
    _ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    {
        printf 'updated=%s\n' "$_ts"
        printf 'zram_algo_cfg=%s\n' "$ZRAM_ALGO"
        printf 'zram_set=%s\n' "$_res"
        printf 'zram_avail=%s\n' "$_avail"
    } > "${LOG_FILE}.tmp" 2>/dev/null && mv -f "${LOG_FILE}.tmp" "$LOG_FILE" 2>/dev/null || true
}

case "$ZRAM_ALGO" in
    lz4|lzo-rle|zstd|stock) ;;
    *)
        log_result "skipped_invalid:${ZRAM_ALGO}"
        exit 0
        ;;
esac

if [ "$ZRAM_ALGO" = "stock" ]; then
    log_result "skipped_stock"
    exit 0
fi

if [ ! -r "$ZRAM_DISKSIZE" ] || [ ! -r "$ZRAM_COMP" ]; then
    log_result "skipped_missing"
    exit 0
fi

IFS= read -r disksize < "$ZRAM_DISKSIZE" 2>/dev/null || disksize=""
disksize="${disksize%$(printf '\r')}"
if [ "$disksize" != "0" ]; then
    log_result "skipped_already_active:${disksize:-unknown}"
    exit 0
fi

IFS= read -r comp_raw < "$ZRAM_COMP" 2>/dev/null || comp_raw=""
comp_raw="${comp_raw%$(printf '\r')}"
comp_avail="$(printf '%s' "$comp_raw" | tr -d '[]')"

case "$comp_raw" in
    *"[${ZRAM_ALGO}]"*)
        log_result "already:${ZRAM_ALGO}" "$comp_avail"
        exit 0
        ;;
esac

case " $comp_avail " in
    *" $ZRAM_ALGO "*) ;;
    *)
        log_result "skipped_unsupported:${ZRAM_ALGO}" "$comp_avail"
        exit 0
        ;;
esac

if [ -w "$ZRAM_COMP" ] && printf '%s\n' "$ZRAM_ALGO" > "$ZRAM_COMP" 2>/dev/null; then
    log_result "applied:${ZRAM_ALGO}" "$comp_avail"
else
    log_result "skipped_write_failed:${ZRAM_ALGO}" "$comp_avail"
fi

exit 0
