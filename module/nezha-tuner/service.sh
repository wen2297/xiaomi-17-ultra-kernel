#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner v2.3.0 — One-Shot Boot Launcher + Bootloop Watchdog
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
GUARD_FILE="$CFG_DIR/boot_guard"
RING_PID_FILE="$CFG_DIR/ring.pid"
MCA_DIR="/sys/class/xm_power/charger/charge_interface"

mkdir -p "$CFG_DIR"

# Release legacy Xiaomi Surge MCA voter safely (string protocol, trailing newline, no chmod)
release_legacy_mca_voter() {
    [ -w "$MCA_DIR/charge_enable" ] && printf 'nezha all 1\n' > "$MCA_DIR/charge_enable" 2>/dev/null || true
    [ -w "$MCA_DIR/input_suspend" ] && printf 'nezha all 0\n' > "$MCA_DIR/input_suspend" 2>/dev/null || true
}

# Wait for Android boot completion plus 25s vendor post-boot settle window
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done
sleep 25

# Bootloop Watchdog:
# If 2 consecutive boots fail to stay alive for 60s, auto-disable module, release legacy MCA voter, and abort.
FAIL_CNT=0
if [ -f "$GUARD_FILE" ]; then
    RAW_CNT="$(tr -dc '0-9' < "$GUARD_FILE" 2>/dev/null)"
    [ -n "$RAW_CNT" ] && FAIL_CNT="$RAW_CNT"
fi

if [ "$FAIL_CNT" -ge 2 ]; then
    release_legacy_mca_voter
    touch "$MODDIR/disable"
    printf 'boot_guard_tripped=1\nfail_count=%s\n' "$FAIL_CNT" > "$CFG_DIR/status.log"
    exit 0
fi

NEXT_CNT=$((FAIL_CNT + 1))
printf '%s\n' "$NEXT_CNT" > "$GUARD_FILE"

# One-shot apply; clear boot_guard after 60s stability window ONLY if --apply succeeded
if /system/bin/sh "$MODDIR/nezha-tunerd.sh" --apply >/dev/null 2>&1; then
    (
        sleep 60
        if [ -f "$RING_PID_FILE" ]; then
            IFS= read -r _rp < "$RING_PID_FILE" 2>/dev/null || _rp=""
            case "$_rp" in
                ""|*[!0-9]*) exit 0 ;;
                *) kill -0 "$_rp" 2>/dev/null || exit 0 ;;
            esac
        fi
        printf '0\n' > "$GUARD_FILE"
    ) </dev/null >/dev/null 2>&1 &
fi
