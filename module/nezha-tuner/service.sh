#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner v2.2.0 — Service Launcher + Layer 4 Bootloop Watchdog
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
GUARD_FILE="$CFG_DIR/boot_guard"
PID_FILE="$CFG_DIR/daemon.pid"
CHILD_PIDS_FILE="$CFG_DIR/child.pids"
MCA_DIR="/sys/class/xm_power/charger/charge_interface"

mkdir -p "$CFG_DIR"

# Release Xiaomi Surge MCA voter safely (string protocol, trailing newline, no chmod)
release_charge_voter() {
    [ -w "$MCA_DIR/charge_enable" ] && printf 'nezha all 1\n' > "$MCA_DIR/charge_enable" 2>/dev/null
    [ -w "$MCA_DIR/input_suspend" ] && printf 'nezha all 0\n' > "$MCA_DIR/input_suspend" 2>/dev/null
}

# Wait for Android boot completion plus 25s vendor post-boot settle window
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done
sleep 25

# Layer 4 Anti-Brick Watchdog:
# If 2 consecutive boots fail to stay alive for 60s, auto-disable module, release MCA voter, and abort.
FAIL_CNT=0
if [ -f "$GUARD_FILE" ]; then
    RAW_CNT="$(tr -dc '0-9' < "$GUARD_FILE" 2>/dev/null)"
    [ -n "$RAW_CNT" ] && FAIL_CNT="$RAW_CNT"
fi

if [ "$FAIL_CNT" -ge 2 ]; then
    release_charge_voter
    touch "$MODDIR/disable"
    printf 'boot_guard_tripped=1\nfail_count=%s\n' "$FAIL_CNT" > "$CFG_DIR/status.log"
    exit 0
fi

NEXT_CNT=$((FAIL_CNT + 1))
printf '%s\n' "$NEXT_CNT" > "$GUARD_FILE"

# Clean up any stale daemon AND its child processes (verify /proc/$pid/cmdline first)
if [ -f "$CHILD_PIDS_FILE" ]; then
    while IFS= read -r cpid || [ -n "$cpid" ]; do
        case "$cpid" in ""|*[!0-9]*) continue ;; esac
        if [ -r "/proc/$cpid/cmdline" ]; then
            ccmd="$(tr '\0' ' ' < "/proc/$cpid/cmdline" 2>/dev/null)"
            case "$ccmd" in
                *nezha-tunerd.sh*|*sh*|*logcat*|*sleep*)
                    pkill -P "$cpid" logcat 2>/dev/null || true
                    kill "$cpid" 2>/dev/null || true
                    ;;
            esac
        fi
    done < "$CHILD_PIDS_FILE"
    rm -f "$CHILD_PIDS_FILE"
fi
if [ -f "$PID_FILE" ]; then
    read -r OLD_PID < "$PID_FILE" 2>/dev/null || OLD_PID=""
    case "$OLD_PID" in
        ""|*[!0-9]*) ;;
        *)
            if [ -r "/proc/$OLD_PID/cmdline" ]; then
                ocmd="$(tr '\0' ' ' < "/proc/$OLD_PID/cmdline" 2>/dev/null)"
                case "$ocmd" in
                    *nezha-tunerd.sh*)
                        pkill -P "$OLD_PID" 2>/dev/null || true
                        kill "$OLD_PID" 2>/dev/null || true
                        ;;
                esac
            fi
            ;;
    esac
    rm -f "$PID_FILE"
fi

# Start FIFO event-driven NezhaTuner v2.2.0 daemon
nohup /system/bin/sh "$MODDIR/nezha-tunerd.sh" >/dev/null 2>&1 &

# Background 60-second stability confirmation clears boot_guard ONLY if daemon is still alive
(
    sleep 60
    if [ -f "$PID_FILE" ]; then
        read -r cur_pid < "$PID_FILE" 2>/dev/null || cur_pid=""
        case "$cur_pid" in
            ""|*[!0-9]*) ;;
            *)
                if [ -r "/proc/$cur_pid/cmdline" ]; then
                    cur_cmd="$(tr '\0' ' ' < "/proc/$cur_pid/cmdline" 2>/dev/null)"
                    case "$cur_cmd" in
                        *nezha-tunerd.sh*)
                            printf '0\n' > "$GUARD_FILE"
                            ;;
                    esac
                fi
                ;;
        esac
    fi
) >/dev/null 2>&1 &
