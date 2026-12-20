#!/system/bin/sh
# Cleanly stop daemon/logcat, release MCA charge voter, restore daily defaults & clean state files on uninstall
MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
PID_FILE="$CFG_DIR/daemon.pid"
CHILD_PIDS_FILE="$CFG_DIR/child.pids"
DOZE_FLAG_FILE="$CFG_DIR/line_doze_added"

# 1. Stop running daemon and its logcat/child processes first (verify cmdline)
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
fi
if [ -f "$PID_FILE" ]; then
    read -r dpid < "$PID_FILE" 2>/dev/null || dpid=""
    case "$dpid" in
        ""|*[!0-9]*) ;;
        *)
            if [ -r "/proc/$dpid/cmdline" ]; then
                dcmd="$(tr '\0' ' ' < "/proc/$dpid/cmdline" 2>/dev/null)"
                case "$dcmd" in
                    *nezha-tunerd.sh*)
                        pkill -P "$dpid" 2>/dev/null || true
                        kill "$dpid" 2>/dev/null || true
                        ;;
                esac
            fi
            ;;
    esac
fi

# 2. Restore touch defaults
[ -x "$MODDIR/bin/nezha_touchctl" ] && "$MODDIR/bin/nezha_touchctl" daily >/dev/null 2>&1 || true

# 3. Xiaomi Surge MCA voter release (string protocol with trailing newline, no chmod)
MCA_DIR="/sys/class/xm_power/charger/charge_interface"
[ -w "$MCA_DIR/charge_enable" ] && printf 'nezha all 1\n' > "$MCA_DIR/charge_enable" 2>/dev/null
[ -w "$MCA_DIR/input_suspend" ] && printf 'nezha all 0\n' > "$MCA_DIR/input_suspend" 2>/dev/null
# Legacy nodes
for n in /sys/class/qcom-battery/input_suspend /sys/class/power_supply/battery/input_suspend /sys/class/power_supply/usb/input_suspend; do
    [ -w "$n" ] && printf '0\n' > "$n" 2>/dev/null
done
[ -w /sys/class/power_supply/battery/charge_control_limit ] && printf '0\n' > /sys/class/power_supply/battery/charge_control_limit 2>/dev/null

# 4. Restore original block I/O schedulers saved before switching to adios
ORIG_IO_SCHED_FILE="$CFG_DIR/orig_io_sched"
if [ -r "$ORIG_IO_SCHED_FILE" ]; then
    while IFS='=' read -r _dev _sched || [ -n "$_dev" ]; do
        case "$_dev" in sd[a-z]*) ;; *) continue ;; esac
        _sched="${_sched%$(printf '\r')}"
        case "$_sched" in ""|*[!a-zA-Z0-9._-]*) continue ;; esac
        _qsched="/sys/block/${_dev}/queue/scheduler"
        if [ -r "$_qsched" ] && [ -w "$_qsched" ]; then
            IFS= read -r _avail < "$_qsched" 2>/dev/null || _avail=""
            _avail="$(printf '%s' "$_avail" | tr -d '[]')"
            case " $_avail " in
                *" $_sched "*) printf '%s\n' "$_sched" > "$_qsched" 2>/dev/null || true ;;
            esac
        fi
    done < "$ORIG_IO_SCHED_FILE"
fi

# 5. Remove LINE from Doze whitelist ONLY if added by this module
if [ -f "$DOZE_FLAG_FILE" ]; then
    dumpsys deviceidle whitelist -jp.naver.line.android >/dev/null 2>&1 || true
fi

rm -f "$CFG_DIR/status.log" "$CFG_DIR/status.log.tmp" \
      "$PID_FILE" "$CHILD_PIDS_FILE" "$CFG_DIR/events.fifo" \
      "$CFG_DIR/boot_guard" "$DOZE_FLAG_FILE" "$ORIG_IO_SCHED_FILE"
exit 0
