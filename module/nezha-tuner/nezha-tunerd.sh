#!/system/bin/sh
# Nezha SM8850 Adaptive Tuner Daemon v2.2.0 (FIFO Event-Driven Route B+)
# v2.2.0: CHT 4G/5G CGNAT/464XLAT tuning (active-iface-only tc), Taiwan app profiles,
#         focus_ring_bridge input mapper, Xiaomi Surge MCA voter bypass/charge limit
# - Zero-fork shell built-in reads + app-switch deduplication (skip redundant daily/status writes)
# - Named pipe (events.fifo) + exec 3<> avoids subshell variable loss & SIGUSR1 races
# - Fixes screen-off charge limit auto-resume on "Not charging" / LAST_CHARGE_SUSPENDED=1
# - Dynamic ADIOS 3 latency tuning (lat_target_read / read_lat_target)
# - Aggressive screen-off UFS 1.5ms hibern8 + batched VM writeback + smart cpuidle (keep qcom-lpm)
# - Hardware health telemetry: io_sched, adios_read_node, core_min_cpus, pstore_crash

MODDIR="${0%/*}"
CFG_DIR="/data/adb/nezha_tuner"
CFG_FILE="$CFG_DIR/config.env"
GAMES_FILE="$CFG_DIR/games.list"
HEAVY_GAMES_FILE="$CFG_DIR/games_heavy.list"
VIDEOS_FILE="$CFG_DIR/videos.list"
TW_APPS_FILE="$CFG_DIR/tw_apps.list"
TW_FIN_FILE="$CFG_DIR/tw_finance.list"
STATUS_FILE="$CFG_DIR/status.log"
GUARD_FILE="$CFG_DIR/boot_guard"
PID_FILE="$CFG_DIR/daemon.pid"
CHILD_PIDS_FILE="$CFG_DIR/child.pids"
FIFO_PATH="$CFG_DIR/events.fifo"
TOUCHCTL="$MODDIR/bin/nezha_touchctl"

DOZE_FLAG_FILE="$CFG_DIR/line_doze_added"
ORIG_IO_SCHED_FILE="$CFG_DIR/orig_io_sched"
ZRAM_INIT_LOG="$CFG_DIR/zram_init.log"

mkdir -p "$CFG_DIR"

# Single-instance lock: stop any existing nezha-tunerd.sh and its logcat/child processes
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
    read -r old_pid < "$PID_FILE" 2>/dev/null || old_pid=""
    case "$old_pid" in
        ""|*[!0-9]*) ;;
        *)
            if [ "$old_pid" != "$$" ] && [ -r "/proc/$old_pid/cmdline" ]; then
                ocmd="$(tr '\0' ' ' < "/proc/$old_pid/cmdline" 2>/dev/null)"
                case "$ocmd" in
                    *nezha-tunerd.sh*)
                        pkill -P "$old_pid" 2>/dev/null || true
                        kill "$old_pid" 2>/dev/null || true
                        sleep 0.2 2>/dev/null || sleep 1
                        ;;
                esac
            fi
            ;;
    esac
fi
printf '%s\n' "$$" > "$PID_FILE"

[ -f "$GAMES_FILE" ] || cp -f "$MODDIR/games.list" "$GAMES_FILE" 2>/dev/null
[ -f "$HEAVY_GAMES_FILE" ] || cp -f "$MODDIR/games_heavy.list" "$HEAVY_GAMES_FILE" 2>/dev/null
[ -f "$VIDEOS_FILE" ] || cp -f "$MODDIR/videos.list" "$VIDEOS_FILE" 2>/dev/null
[ -f "$TW_APPS_FILE" ] || cp -f "$MODDIR/tw_apps.list" "$TW_APPS_FILE" 2>/dev/null
[ -f "$TW_FIN_FILE" ] || cp -f "$MODDIR/tw_finance.list" "$TW_FIN_FILE" 2>/dev/null

# Safe sysfs/procfs writer: chmod 644 only when file exists and is not writable
w() {
    [ -e "$1" ] || return 0
    if [ ! -w "$1" ]; then
        chmod 644 "$1" 2>/dev/null || true
    fi
    [ -w "$1" ] && printf '%s\n' "$2" > "$1" 2>/dev/null || true
}

# Like w(), but returns non-zero on failure so callers know whether the write succeeded
w_rc() {
    [ -e "$1" ] || return 1
    if [ ! -w "$1" ]; then
        chmod 644 "$1" 2>/dev/null || true
    fi
    [ -w "$1" ] || return 1
    printf '%s\n' "$2" > "$1" 2>/dev/null
}

# Pure-shell single-line reader (zero fork+exec)
read_line() {
    _rl_out=""
    if [ -r "$1" ]; then
        IFS= read -r _rl_out < "$1" 2>/dev/null || true
    fi
    _rl_out="${_rl_out%$(printf '\r')}"
}

# Write uclamp across both legacy /dev/cpuctl and cgroup v2 /sys/fs/cgroup
w_uclamp() {
    grp="$1"
    node="$2"
    val="$3"
    w "/dev/cpuctl/$grp/$node" "$val"
    w "/sys/fs/cgroup/$grp/$node" "$val"
}

# Fast fixed-string package list lookup
pkg_in_list() {
    [ -n "$1" ] && [ -f "$2" ] && grep -Fxq "$1" "$2" 2>/dev/null
}

# Detect ROM environment once at startup
MIUI_VER="$(getprop ro.miui.ui.version.name 2>/dev/null)"
OS_VER="$(getprop ro.mi.os.version.name 2>/dev/null)"
if [ -n "$MIUI_VER" ] || [ -n "$OS_VER" ]; then
    ROM_TYPE="hyperos"
else
    ROM_TYPE="aosp"
fi

# Congestion-control availability helper (reads tcp_available_congestion_control)
cong_avail() {
    read_line /proc/sys/net/ipv4/tcp_available_congestion_control
    case " $_rl_out " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# Detect the best low-latency algo actually compiled in: bbr3 -> bbr -> cubic
if cong_avail bbr3; then
    BBR_ALGO="bbr3"
elif cong_avail bbr; then
    BBR_ALGO="bbr"
else
    BBR_ALGO="cubic"
fi
DAILY_ALGO="cubic"
cong_avail cubic || DAILY_ALGO="$BBR_ALGO"
WEAK_ALGO="westwood"
cong_avail westwood || WEAK_ALGO="$DAILY_ALGO"

# Dynamically probe SM8850 UFS 4.1 controller path (soc/ vs soc@0/)
UFS_DIR=""
for cand in \
    /sys/devices/platform/soc/1d84000.ufshc \
    /sys/devices/platform/soc@0/1d84000.ufshc; do
    if [ -d "$cand" ]; then
        UFS_DIR="$cand"
        break
    fi
done

# Dynamically probe ADIOS 3 latency nodes (called AFTER switching sd* scheduler to adios)
ADIOS_READ_NODE="n/a"
ADIOS_HAS_WIN="0"
probe_adios_nodes() {
    ADIOS_READ_NODE="n/a"
    ADIOS_HAS_WIN="0"
    for _ad in /sys/block/sda/queue/iosched /sys/block/sd*/queue/iosched; do
        [ -d "$_ad" ] || continue
        if [ -e "$_ad/lat_target_read" ]; then
            ADIOS_READ_NODE="lat_target_read"
        elif [ -e "$_ad/read_lat_target" ]; then
            ADIOS_READ_NODE="read_lat_target"
        fi
        [ -e "$_ad/global_latency_window" ] && ADIOS_HAS_WIN="1"
        if [ "$ADIOS_READ_NODE" != "n/a" ] || [ "$ADIOS_HAS_WIN" = "1" ]; then
            break
        fi
    done
}

# Compute RAM-aware MGLRU min_ttl_ms (12GB -> 1000ms, 16GB+ -> 1500ms)
MEM_KB="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
if [ -n "$MEM_KB" ] && [ "$MEM_KB" -ge 14500000 ]; then
    MGLRU_TTL_MS="1500"
else
    MGLRU_TTL_MS="1000"
fi

# Safe probe: mi_disp sysfs path (nezha-w-oss mi_disp_sysfs.c)
MI_DISP_PARAM=""
MI_DISP_PANEL=""
for d in /sys/class/mi_display/disp-DSI-0 /sys/class/mi_display/disp-DSI-1; do
    if [ -e "$d/disp_param" ]; then
        MI_DISP_PARAM="$d/disp_param"
        [ -r "$d/panel_info" ] && MI_DISP_PANEL="$d/panel_info"
        break
    fi
done

# Safe probe: Leica focus_ring_bridge (real device: input "maxic, focus_ring_bridge",
# sysfs /sys/devices/platform/soc/soc:xiaomi_focus_ring/input/input*, EV=5 relative wheel)
FOCUS_RING_NODE=""
FOCUS_RING_EVENT=""
ring_in=0
if [ -r /proc/bus/input/devices ]; then
    while IFS= read -r _l; do
        case "$_l" in
            N:*focus_ring_bridge*) ring_in=1 ;;
            H:\ Handlers=*)
                if [ "$ring_in" = "1" ]; then
                    for tok in ${_l#H: Handlers=}; do
                        case "$tok" in event*) FOCUS_RING_EVENT="/dev/input/$tok" ;; esac
                    done
                    ring_in=0
                fi
                ;;
            "") ring_in=0 ;;
        esac
    done < /proc/bus/input/devices
fi
if [ -z "$FOCUS_RING_EVENT" ]; then
    for ev in /sys/devices/platform/soc/soc:xiaomi_focus_ring/input/input*/event*; do
        [ -e "$ev" ] && FOCUS_RING_EVENT="/dev/input/${ev##*/}" && break
    done
fi
for fr in \
    /sys/class/focus_ring/mode \
    /sys/devices/virtual/focus_ring/focus_ring_bridge/mode \
    /sys/module/focus_ring_bridge/parameters/mode \
    /proc/focus_ring_bridge/mode; do
    if [ -e "$fr" ]; then
        FOCUS_RING_NODE="$fr"
        break
    fi
done
if [ -n "$FOCUS_RING_NODE" ] || [ -n "$FOCUS_RING_EVENT" ]; then
    FOCUS_RING_STATE="detected"
elif grep -qw 'focus_ring_bridge' /proc/modules 2>/dev/null; then
    FOCUS_RING_STATE="module_loaded"
else
    FOCUS_RING_STATE="unsupported"
fi

# Safe probe: charge control. Priority: Xiaomi Surge MCA voter nodes -> legacy nodes.
# MCA blacklist (NEVER read/write/chmod): shipmode_count_reset ovpgate fsw cc_toggle pps_ptf
MCA_DIR="/sys/class/xm_power/charger/charge_interface"
CHARGE_NODE=""
CHARGE_NODE_TYPE="none"
CCL_MAX=""
if [ -e "$MCA_DIR/charge_enable" ]; then
    CHARGE_NODE="$MCA_DIR/charge_enable"
    CHARGE_NODE_TYPE="mca_charge_enable"
elif [ -e "$MCA_DIR/input_suspend" ]; then
    CHARGE_NODE="$MCA_DIR/input_suspend"
    CHARGE_NODE_TYPE="mca_input_suspend"
else
    for cn in \
        /sys/class/qcom-battery/input_suspend \
        /sys/class/power_supply/battery/input_suspend \
        /sys/class/power_supply/usb/input_suspend; do
        if [ -e "$cn" ]; then
            CHARGE_NODE="$cn"
            CHARGE_NODE_TYPE="input_suspend"
            break
        fi
    done
fi
if [ -z "$CHARGE_NODE" ] && [ -e /sys/class/power_supply/battery/charge_control_limit ]; then
    read_line /sys/class/power_supply/battery/charge_control_limit_max
    CCL_MAX="$_rl_out"
    if [ -n "$CCL_MAX" ]; then
        CHARGE_NODE="/sys/class/power_supply/battery/charge_control_limit"
        CHARGE_NODE_TYPE="charge_control_limit"
    fi
fi
if [ -z "$CHARGE_NODE" ] && [ -e /sys/class/power_supply/battery/charging_enabled ]; then
    CHARGE_NODE="/sys/class/power_supply/battery/charging_enabled"
    CHARGE_NODE_TYPE="charging_enabled"
fi

# Pure-shell battery readers (zero fork+exec)
get_batt_temp_deci() {
    read_line /sys/class/power_supply/battery/temp
    case "$_rl_out" in
        ""|*[!0-9-]*) printf '0' ;;
        *)           printf '%s' "$_rl_out" ;;
    esac
}

get_batt_cap() {
    read_line /sys/class/power_supply/battery/capacity
    case "$_rl_out" in
        ""|*[!0-9]*) printf '50' ;;
        *)           printf '%s' "$_rl_out" ;;
    esac
}

get_batt_status() {
    read_line /sys/class/power_supply/battery/status
    if [ -n "$_rl_out" ]; then
        printf '%s' "$_rl_out"
    else
        printf 'Unknown'
    fi
}

# Battery current in mA (current_now is uA; 0 = bypass direct supply)
get_batt_current_ma() {
    read_line /sys/class/power_supply/battery/current_now
    case "$_rl_out" in
        ""|-|*[!0-9-]*) printf '0' ;;
        *)              printf '%s' "$((_rl_out / 1000))" ;;
    esac
}

is_plugged() {
    read_line /sys/class/power_supply/usb/online
    [ "$_rl_out" = "1" ] && return 0
    read_line /sys/class/power_supply/wireless/online
    [ "$_rl_out" = "1" ]
}

# Active default-route interface only (never iterate rmnet_data*: protects VoLTE/VoWiFi IMS)
get_active_iface() {
    _ai=""
    _out="$(ip route get 1.1.1.1 2>/dev/null)"
    [ -n "$_out" ] || _out="$(ip route show default 2>/dev/null)"
    _prev=""
    for tok in $_out; do
        if [ "$_prev" = "dev" ]; then
            _ai="$tok"
            break
        fi
        _prev="$tok"
    done
    printf '%s' "$_ai"
}

extract_active_sched() {
    case "$1" in
        *\[*\]*)
            _s="${1#*\[}"
            printf '%s' "${_s%%\]*}"
            ;;
        *)
            printf '%s' "${1:-n/a}"
            ;;
    esac
}

get_io_sched() {
    read_line /sys/block/sda/queue/scheduler
    extract_active_sched "$_rl_out"
}

save_orig_io_sched() {
    _dev="$1"
    _cur="$2"
    [ -n "$_dev" ] && [ -n "$_cur" ] && [ "$_cur" != "n/a" ] || return 0
    if [ -f "$ORIG_IO_SCHED_FILE" ] && grep -q "^${_dev}=" "$ORIG_IO_SCHED_FILE" 2>/dev/null; then
        return 0
    fi
    printf '%s=%s\n' "$_dev" "$_cur" >> "$ORIG_IO_SCHED_FILE" 2>/dev/null || true
}

restore_io_sched() {
    [ -r "$ORIG_IO_SCHED_FILE" ] || return 0
    while IFS='=' read -r _dev _sched || [ -n "$_dev" ]; do
        case "$_dev" in sd[a-z]*) ;; *) continue ;; esac
        _sched="${_sched%$(printf '\r')}"
        case "$_sched" in ""|*[!a-zA-Z0-9._-]*) continue ;; esac
        _qsched="/sys/block/${_dev}/queue/scheduler"
        [ -r "$_qsched" ] || continue
        read_line "$_qsched"
        _avail="$(printf '%s' "$_rl_out" | tr -d '[]')"
        case " $_avail " in
            *" $_sched "*)
                w_rc "$_qsched" "$_sched" || true
                ;;
        esac
    done < "$ORIG_IO_SCHED_FILE"
    rm -f "$ORIG_IO_SCHED_FILE"
}

# Switch sd* to adios BEFORE probing ADIOS_READ_NODE; restore original scheduler when disabled
LAST_IO_SCHED_OPT=""
apply_io_sched_policy() {
    [ "$IO_SCHED_ADIOS" = "$LAST_IO_SCHED_OPT" ] && return 0
    if [ "$IO_SCHED_ADIOS" = "1" ]; then
        for blk in /sys/block/sd*; do
            _qsched="$blk/queue/scheduler"
            [ -r "$_qsched" ] || continue
            read_line "$_qsched"
            _avail="$(printf '%s' "$_rl_out" | tr -d '[]')"
            case " $_avail " in
                *" adios "*) ;;
                *) continue ;;
            esac
            _cur="$(extract_active_sched "$_rl_out")"
            _dev="${blk##*/}"
            if [ "$_cur" != "adios" ]; then
                save_orig_io_sched "$_dev" "$_cur"
                w_rc "$_qsched" adios || true
            fi
        done
    else
        restore_io_sched
    fi
    probe_adios_nodes
    LAST_ADIOS_SIG=""
    LAST_IO_SCHED_OPT="$IO_SCHED_ADIOS"
}

# Load unified WebUI config.env with mtime tracking
LAST_CFG_MTIME=""
load_config() {
    force_load="${1:-0}"
    cur_mtime=""
    if [ -f "$CFG_FILE" ]; then
        cur_mtime="$(stat -c '%Y' "$CFG_FILE" 2>/dev/null || echo '1')"
    fi
    if [ "$force_load" != "1" ] && [ -n "$LAST_CFG_MTIME" ] && [ "$cur_mtime" = "$LAST_CFG_MTIME" ]; then
        CFG_CHANGED="0"
        return 0
    fi
    CFG_CHANGED="1"
    LAST_CFG_MTIME="$cur_mtime"

    MODE="auto"
    NET_RESCUE="auto"
    TOUCH_RATE="auto"
    TOUCH_WET="0"
    TOUCH_EDGE="1"
    DISP_HBM="0"
    DISP_CABC="0"
    DISP_DC="0"
    FOCUS_RING_MODE="off"
    CHARGE_LIMIT="0"
    CHARGE_BYPASS="0"
    CHT_TUNE="1"
    TW_APP_OPT="1"
    TW_DOZE_WHITELIST="1"
    GAME_AUTO_BYPASS="0"
    DAILY_NET_PROFILE="bbr3_fq"
    IO_SCHED_ADIOS="1"
    ZRAM_ALGO="lz4"

    if [ -f "$CFG_FILE" ]; then
        while IFS='=' read -r k v || [ -n "$k" ]; do
            case "$k" in
                ""|\#*) continue ;;
                MODE)              MODE="$v" ;;
                NET_RESCUE)        NET_RESCUE="$v" ;;
                TOUCH_RATE)        TOUCH_RATE="$v" ;;
                TOUCH_WET)         TOUCH_WET="$v" ;;
                TOUCH_EDGE)        TOUCH_EDGE="$v" ;;
                DISP_HBM)          DISP_HBM="$v" ;;
                DISP_CABC)         DISP_CABC="$v" ;;
                DISP_DC)           DISP_DC="$v" ;;
                FOCUS_RING_MODE)   FOCUS_RING_MODE="$v" ;;
                CHARGE_LIMIT)      CHARGE_LIMIT="$v" ;;
                CHARGE_BYPASS)     CHARGE_BYPASS="$v" ;;
                CHT_TUNE)          CHT_TUNE="$v" ;;
                TW_APP_OPT)        TW_APP_OPT="$v" ;;
                TW_DOZE_WHITELIST) TW_DOZE_WHITELIST="$v" ;;
                GAME_AUTO_BYPASS)  GAME_AUTO_BYPASS="$v" ;;
                DAILY_NET_PROFILE) DAILY_NET_PROFILE="$v" ;;
                IO_SCHED_ADIOS)    IO_SCHED_ADIOS="$v" ;;
                ZRAM_ALGO)         ZRAM_ALGO="$v" ;;
            esac
        done < "$CFG_FILE"
    fi
}

# Delta-cached ADIOS 3 latency tuning across UFS sd* devices
LAST_ADIOS_SIG=""
apply_adios_tuning() {
    win_ns="$1"
    read_ns="$2"
    [ "$ADIOS_READ_NODE" = "n/a" ] && [ "$ADIOS_HAS_WIN" = "0" ] && return 0

    sig="${win_ns}|${read_ns}"
    [ "$sig" = "$LAST_ADIOS_SIG" ] && return 0

    for blk in /sys/block/sd*; do
        [ -d "$blk/queue/iosched" ] || continue
        [ "$ADIOS_HAS_WIN" = "1" ] && w "$blk/queue/iosched/global_latency_window" "$win_ns"
        [ "$ADIOS_READ_NODE" != "n/a" ] && w "$blk/queue/iosched/$ADIOS_READ_NODE" "$read_ns"
    done
    LAST_ADIOS_SIG="$sig"
}

# Delta-cached network stack: tc qdisc & RPS apply ONLY on the active default-route interface
LAST_QDISC=""
LAST_CONG=""
LAST_NET_IFACE=""
LAST_RPS_IFACE="__init__"
ACTIVE_IFACE=""
apply_net_stack() {
    qdisc="$1"
    cong="$2"
    ACTIVE_IFACE="$(get_active_iface)"

    if [ "$qdisc" = "$LAST_QDISC" ] && [ "$cong" = "$LAST_CONG" ] && [ "$ACTIVE_IFACE" = "$LAST_NET_IFACE" ]; then
        return 0
    fi

    w /proc/sys/net/core/default_qdisc "$qdisc"
    w /proc/sys/net/ipv4/tcp_congestion_control "$cong"

    # Only write RPS on the active default interface (never touch other rmnet_data* / IMS interfaces)
    if [ -n "$ACTIVE_IFACE" ] && [ "$ACTIVE_IFACE" != "$LAST_RPS_IFACE" ]; then
        devpath="/sys/class/net/$ACTIVE_IFACE"
        if [ -d "$devpath" ]; then
            w /proc/sys/net/core/rps_sock_flow_entries 32768
            qcnt=0
            for rps in "$devpath"/queues/rx-*/rps_cpus; do
                [ -e "$rps" ] && qcnt=$((qcnt + 1))
            done
            [ "$qcnt" -lt 1 ] && qcnt=1
            flow_cnt=$((32768 / qcnt))

            for qdir in "$devpath"/queues/rx-*; do
                [ -d "$qdir" ] || continue
                w "$qdir/rps_cpus" 3f
                w "$qdir/rps_flow_cnt" "$flow_cnt"
            done
        fi
        LAST_RPS_IFACE="$ACTIVE_IFACE"
    fi

    if [ -n "$ACTIVE_IFACE" ] && command -v tc >/dev/null 2>&1; then
        tc qdisc replace dev "$ACTIVE_IFACE" root "$qdisc" >/dev/null 2>&1 || true
    fi

    LAST_QDISC="$qdisc"
    LAST_CONG="$cong"
    LAST_NET_IFACE="$ACTIVE_IFACE"
}

# Daily & screen-off default network profile (default: detected bbr3/bbr + fq)
apply_daily_net_stack() {
    if [ "$DAILY_NET_PROFILE" = "cubic_fq_codel" ]; then
        apply_net_stack fq_codel "$DAILY_ALGO"
    else
        apply_net_stack fq "$BBR_ALGO"
    fi
}

# CHT (Chunghwa Telecom) CGNAT / 464XLAT keepalive & MTU baseline (toggle: CHT_TUNE)
ORIG_KA_TIME="7200"
ORIG_KA_INTVL="75"
ORIG_KA_PROBES="9"
ORIG_TCP_MTU_PROBING="0"
LAST_CHT_SIG=""
apply_cht_sysctls() {
    sig="$CHT_TUNE"
    [ "$sig" = "$LAST_CHT_SIG" ] && return 0
    if [ "$CHT_TUNE" = "1" ]; then
        w /proc/sys/net/ipv4/tcp_keepalive_time 240
        w /proc/sys/net/ipv4/tcp_keepalive_intvl 30
        w /proc/sys/net/ipv4/tcp_keepalive_probes 4
        w /proc/sys/net/ipv4/tcp_mtu_probing 1
    else
        w /proc/sys/net/ipv4/tcp_keepalive_time "$ORIG_KA_TIME"
        w /proc/sys/net/ipv4/tcp_keepalive_intvl "$ORIG_KA_INTVL"
        w /proc/sys/net/ipv4/tcp_keepalive_probes "$ORIG_KA_PROBES"
        w /proc/sys/net/ipv4/tcp_mtu_probing "$ORIG_TCP_MTU_PROBING"
    fi
    LAST_CHT_SIG="$sig"
}

# Mobile (rmnet*) anti-jitter params, applied after restore_stock_core_and_tcp in daily profile
is_mobile_iface() {
    case "$ACTIVE_IFACE" in
        rmnet*|ccmni*) return 0 ;;
    esac
    return 1
}

# Delta-cached Wi-Fi power-save toggle across active wlan* interfaces
LAST_WIFI_PS=""
set_wifi_powersave() {
    ps_mode="$1" # "on" or "off"
    [ "$ps_mode" = "$LAST_WIFI_PS" ] && return 0

    for devpath in /sys/class/net/wlan*; do
        [ -d "$devpath" ] || continue
        iface="${devpath##*/}"
        read_line "$devpath/operstate"
        state="$_rl_out"
        [ "$state" = "up" ] || [ "$state" = "unknown" ] || continue

        if command -v iw >/dev/null 2>&1; then
            iw dev "$iface" set power_save "$ps_mode" >/dev/null 2>&1 || true
        fi
        if command -v wpa_cli >/dev/null 2>&1; then
            if [ "$ps_mode" = "off" ]; then
                wpa_cli -i "$iface" driver SETPOWERMODE 0 >/dev/null 2>&1 || true
            else
                wpa_cli -i "$iface" driver SETPOWERMODE 1 >/dev/null 2>&1 || true
            fi
        fi
    done
    LAST_WIFI_PS="$ps_mode"
}

# Check if HyperOS Game Turbo is actively controlling touch IC
is_game_turbo_active() {
    [ "$(getprop vendor.touch.game_mode 2>/dev/null)" = "1" ] || \
    [ "$(getprop persist.sys.miui.game.mode 2>/dev/null)" = "1" ]
}

# Delta-cached touch controls: avoids daily->300 reset-bounce on app switches
LAST_TOUCH_SIG=""
apply_touch_controls() {
    prof="$1"
    [ -x "$TOUCHCTL" ] || return 0

    if is_game_turbo_active; then
        TOUCH_OWNER="hyperos_game_turbo"
        LAST_TOUCH_SIG="game_turbo"
        return 0
    fi
    TOUCH_OWNER="nezha_touchctl"

    sig="${prof}|${TOUCH_RATE}|${TOUCH_WET}|${TOUCH_EDGE}"
    [ "$sig" = "$LAST_TOUCH_SIG" ] && return 0

    if [ "$prof" = "game" ]; then
        "$TOUCHCTL" game >/dev/null 2>&1 || true
    else
        case "$LAST_TOUCH_SIG" in
            game\|*|"") "$TOUCHCTL" daily >/dev/null 2>&1 || true ;;
        esac
        case "$TOUCH_RATE" in
            300|eco|auto) "$TOUCHCTL" rate "$TOUCH_RATE" >/dev/null 2>&1 || true ;;
        esac
    fi

    "$TOUCHCTL" wet "$TOUCH_WET" >/dev/null 2>&1 || true
    "$TOUCHCTL" edge "$TOUCH_EDGE" >/dev/null 2>&1 || true
    LAST_TOUCH_SIG="$sig"
}

# Delta-cached mi_disp controls: never writes 0 when feature was never enabled
# HBM thermal hysteresis: throttle >= 42.0C, resume < 40.0C
LAST_DISP_HBM="0"
LAST_DISP_CABC="0"
LAST_DISP_DC="0"
apply_display_controls() {
    temp_deci="$1"
    [ -n "$MI_DISP_PARAM" ] || return 0

    if [ "$DISP_HBM" != "1" ]; then
        HBM_THROTTLED="0"
    elif [ "$temp_deci" -ge 420 ]; then
        HBM_THROTTLED="1"
    elif [ "$HBM_THROTTLED" = "1" ] && [ "$temp_deci" -lt 400 ]; then
        HBM_THROTTLED="0"
    fi

    eff_hbm="$DISP_HBM"
    [ "$HBM_THROTTLED" = "1" ] && eff_hbm="0"

    if [ "$eff_hbm" != "$LAST_DISP_HBM" ]; then
        w "$MI_DISP_PARAM" "1 ${eff_hbm}"
        LAST_DISP_HBM="$eff_hbm"
    fi
    if [ "$DISP_CABC" != "$LAST_DISP_CABC" ]; then
        w "$MI_DISP_PARAM" "28 ${DISP_CABC}"
        LAST_DISP_CABC="$DISP_CABC"
    fi
    if [ "$DISP_DC" != "$LAST_DISP_DC" ]; then
        w "$MI_DISP_PARAM" "8 ${DISP_DC}"
        LAST_DISP_DC="$DISP_DC"
    fi
}

# Parse 8-hex-digit 32-bit two's-complement value safely on both 32-bit mksh and 64-bit sh
parse_s32_hex() {
    _h="$1"
    case "$_h" in
        [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;;
        *) _s32=0; return 1 ;;
    esac
    _lo="$((0x${_h#????}))"
    _hi="$((0x${_h%????}))"
    if [ "$_hi" -ge 32768 ]; then
        _hi=$((_hi - 65536))
    fi
    _s32=$((_hi * 65536 + _lo))
    return 0
}

# Focus-ring input mapper (getevent on the resolved /dev/input/eventX); released in camera
RING_PID=""
ring_mapper() {
    rdev="$1"
    rmode="$2"
    getevent -q "$rdev" 2>/dev/null | while read -r f1 f2 f3 f4; do
        case "$f1" in
            /dev/*:) rtype="$f2"; rcode="$f3"; rval="$f4" ;;
            *)       rtype="$f1"; rcode="$f2"; rval="$f3" ;;
        esac
        [ "$rtype" = "0002" ] || continue
        case "$rcode" in
            0000|0001|0006|0007|0008) ;;
            *) continue ;;
        esac
        parse_s32_hex "$rval" || continue
        delta="$_s32"
        [ "$delta" -eq 0 ] && continue
        [ "$delta" -gt 5 ] && delta=5
        [ "$delta" -lt -5 ] && delta=-5
        case "$rmode" in
            volume)
                if [ "$delta" -gt 0 ]; then
                    kcode=24; steps="$delta"
                else
                    kcode=25; steps=$((-delta))
                fi
                i=0
                while [ "$i" -lt "$steps" ]; do
                    input keyevent "$kcode"
                    i=$((i + 1))
                done
                ;;
            scroll)
                if [ "$delta" -gt 0 ]; then
                    dist=$((delta * 300))
                    [ "$dist" -gt 900 ] && dist=900
                    input swipe 540 1100 540 $((1100 + dist)) 60
                else
                    dist=$((-delta * 300))
                    [ "$dist" -gt 900 ] && dist=900
                    input swipe 540 1400 540 $((1400 - dist)) 60
                fi
                ;;
            brightness)
                cur="$(settings get system screen_brightness 2>/dev/null)"
                case "$cur" in ""|*[!0-9]*) continue ;; esac
                cur=$((cur + delta * 12))
                [ "$cur" -lt 1 ] && cur=1
                [ "$cur" -gt 255 ] && cur=255
                settings put system screen_brightness "$cur" >/dev/null 2>&1
                ;;
        esac
    done
}

stop_ring_mapper() {
    if [ -n "$RING_PID" ]; then
        kill "$RING_PID" 2>/dev/null || true
        RING_PID=""
    fi
    [ -n "$FOCUS_RING_EVENT" ] && pkill -f "getevent -q $FOCUS_RING_EVENT" 2>/dev/null || true
}

# Delta-cached Leica focus_ring_bridge control (auto-restore native zoom in MiuiCamera)
LAST_FOCUS_RING="native"
apply_focus_ring_control() {
    fg="$1"
    [ -n "$FOCUS_RING_NODE" ] || [ -n "$FOCUS_RING_EVENT" ] || return 0

    want_ring="native"
    case "$fg" in
        com.android.camera|com.miui.camera|com.xiaomi.camera*)
            want_ring="native"
            ;;
        *)
            case "$FOCUS_RING_MODE" in
                scroll|volume|brightness) want_ring="$FOCUS_RING_MODE" ;;
                *)                        want_ring="native" ;;
            esac
            ;;
    esac

    if [ "$SCREEN_ON" = "0" ]; then
        want_ring="native"
    fi

    if [ "$want_ring" != "$LAST_FOCUS_RING" ]; then
        [ -n "$FOCUS_RING_NODE" ] && w "$FOCUS_RING_NODE" "$want_ring"
        if [ -n "$FOCUS_RING_EVENT" ]; then
            stop_ring_mapper
            if [ "$want_ring" != "native" ] && command -v getevent >/dev/null 2>&1; then
                ring_mapper "$FOCUS_RING_EVENT" "$want_ring" >/dev/null 2>&1 &
                RING_PID=$!
            fi
        fi
        LAST_FOCUS_RING="$want_ring"
    fi
}

# Xiaomi Surge MCA voter write: string "nezha all <0|1>\n", never chmod, blacklist nodes untouched
mca_write() {
    [ -w "$CHARGE_NODE" ] || return 1
    printf 'nezha all %s\n' "$1" > "$CHARGE_NODE" 2>/dev/null
}

# charge_write <1=suspend|0=resume>; returns 0 only if write succeeded
charge_write() {
    cw="$1"
    case "$CHARGE_NODE_TYPE" in
        mca_charge_enable)
            if [ "$cw" = "1" ]; then mca_write 0; else mca_write 1; fi
            ;;
        mca_input_suspend)
            mca_write "$cw"
            ;;
        input_suspend)
            w_rc "$CHARGE_NODE" "$cw"
            ;;
        charge_control_limit)
            if [ "$cw" = "1" ]; then w_rc "$CHARGE_NODE" "$CCL_MAX"; else w_rc "$CHARGE_NODE" 0; fi
            ;;
        charging_enabled)
            if [ "$cw" = "1" ]; then w_rc "$CHARGE_NODE" 0; else w_rc "$CHARGE_NODE" 1; fi
            ;;
        *)
            return 1
            ;;
    esac
}

# Delta-cached battery charge limit / bypass / game auto-bypass (never writes 0 if never engaged)
LAST_CHARGE_SUSPENDED="0"
LIMIT_HOLD="0"
apply_charge_control() {
    [ -n "$CHARGE_NODE" ] || return 0

    # Unplug watchdog: release voter immediately
    if ! is_plugged; then
        LIMIT_HOLD="0"
        if [ "$LAST_CHARGE_SUSPENDED" = "1" ]; then
            if charge_write 0; then
                LAST_CHARGE_SUSPENDED="0"
            fi
        fi
        return 0
    fi

    cap="$(get_batt_cap)"
    if [ "$CHARGE_LIMIT" -ge 50 ] 2>/dev/null && [ "$CHARGE_LIMIT" -le 95 ] 2>/dev/null; then
        resume_thresh=$((CHARGE_LIMIT - 3))
        if [ "$cap" -ge "$CHARGE_LIMIT" ]; then
            LIMIT_HOLD="1"
        elif [ "$cap" -le "$resume_thresh" ]; then
            LIMIT_HOLD="0"
        fi
    else
        LIMIT_HOLD="0"
    fi

    want_suspend="0"
    [ "$CHARGE_BYPASS" = "1" ] && want_suspend="1"
    [ "$LIMIT_HOLD" = "1" ] && want_suspend="1"
    if [ "$GAME_AUTO_BYPASS" = "1" ] && [ "$SCREEN_ON" = "1" ]; then
        case "$CURRENT_PROFILE" in
            game_heavy|game_light) want_suspend="1" ;;
        esac
    fi

    if [ "$want_suspend" != "$LAST_CHARGE_SUSPENDED" ]; then
        if charge_write "$want_suspend"; then
            LAST_CHARGE_SUSPENDED="$want_suspend"
        fi
    fi
}

# Always hand charging back to the stock voter (daemon stop / module disable)
charge_release() {
    [ -n "$CHARGE_NODE" ] || return 0
    if charge_write 0; then
        LAST_CHARGE_SUSPENDED="0"
    fi
}

# LINE Doze whitelist (after 60s boot watchdog has cleared boot_guard)
DOZE_ADDED="0"
[ -f "$DOZE_FLAG_FILE" ] && DOZE_ADDED="1"
LINE_MISSING="0"
apply_doze_whitelist() {
    read_line "$GUARD_FILE"
    [ "${_rl_out:-0}" = "0" ] || return 0
    if [ "$TW_DOZE_WHITELIST" = "1" ] && [ "$TW_APP_OPT" = "1" ]; then
        [ "$DOZE_ADDED" = "1" ] && return 0
        [ "$LINE_MISSING" = "1" ] && return 0
        if pm list packages jp.naver.line.android 2>/dev/null | grep -Fxq 'package:jp.naver.line.android'; then
            if dumpsys deviceidle whitelist +jp.naver.line.android >/dev/null 2>&1; then
                : > "$DOZE_FLAG_FILE"
                DOZE_ADDED="1"
            fi
        else
            LINE_MISSING="1"
        fi
    elif [ -f "$DOZE_FLAG_FILE" ]; then
        dumpsys deviceidle whitelist -jp.naver.line.android >/dev/null 2>&1 || true
        rm -f "$DOZE_FLAG_FILE"
        DOZE_ADDED="0"
    fi
}

# One-time boot baseline + cache stock core_ctl & TCP values + smart cpuidle fallback
ORIG_CPU0_MIN="0"
ORIG_CPU6_MIN="0"
ORIG_NOTSENT_LOWAT="131072"
ORIG_LIMIT_OUT="262144"

apply_common_baseline() {
    # Switch sd* I/O scheduler to adios FIRST (saving orig_io_sched), then probe ADIOS nodes
    apply_io_sched_policy

    # Cache stock defaults BEFORE any game profile ever modifies them
    read_line /sys/devices/system/cpu/cpu0/core_ctl/min_cpus
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_CPU0_MIN="$_rl_out" ;; esac
    read_line /sys/devices/system/cpu/cpu6/core_ctl/min_cpus
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_CPU6_MIN="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_notsent_lowat
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_NOTSENT_LOWAT="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_limit_output_bytes
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_LIMIT_OUT="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_keepalive_time
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_KA_TIME="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_keepalive_intvl
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_KA_INTVL="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_keepalive_probes
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_KA_PROBES="$_rl_out" ;; esac
    read_line /proc/sys/net/ipv4/tcp_mtu_probing
    case "$_rl_out" in ""|*[!0-9]*) ORIG_TCP_MTU_PROBING="0" ;; *) ORIG_TCP_MTU_PROBING="$_rl_out" ;; esac

    read_line /proc/sys/vm/vfs_cache_pressure
    case "$_rl_out" in ""|*[!0-9]*) ORIG_VFS_CACHE_PRESSURE="100" ;; *) ORIG_VFS_CACHE_PRESSURE="$_rl_out" ;; esac

    ORIG_READ_AHEAD="128"
    read_line /sys/block/sda/queue/read_ahead_kb
    case "$_rl_out" in ""|*[!0-9]*) ;; *) ORIG_READ_AHEAD="$_rl_out" ;; esac

    # Smart cpuidle governor: upgrade generic "menu" -> "teo", strictly preserve "qcom-lpm"
    read_line /sys/devices/system/cpu/cpuidle/current_governor
    if [ "$_rl_out" = "menu" ] && grep -qw 'teo' /sys/devices/system/cpu/cpuidle/available_governors 2>/dev/null; then
        w /sys/devices/system/cpu/cpuidle/current_governor teo
    fi

    w /proc/sys/kernel/sched_schedstats 0
    w /proc/sys/kernel/printk_devkmsg off
    w /sys/kernel/tracing/tracing_on 0

    w /proc/sys/vm/page-cluster 0
    w /proc/sys/vm/stat_interval 30
    w /proc/sys/vm/compaction_proactiveness 0
    w /proc/sys/vm/watermark_boost_factor 0
    w /proc/sys/vm/watermark_scale_factor 40
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"

    if [ -n "$UFS_DIR" ]; then
        w "$UFS_DIR/clkgate_enable" 1
        w "$UFS_DIR/clkscale_enable" 1
        w "$UFS_DIR/auto_hibern8" 5000
    fi

    for blk in /sys/block/sd* /sys/block/dm-*; do
        [ -d "$blk/queue" ] || continue
        w "$blk/queue/iostats" 0
        w "$blk/queue/add_random" 0
        w "$blk/queue/rq_affinity" 2
    done

    w /proc/sys/net/core/rmem_default 524288
    w /proc/sys/net/core/wmem_default 524288
    w /proc/sys/net/ipv4/udp_rmem_min 16384
    w /proc/sys/net/ipv4/udp_wmem_min 16384
    w /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 1
    w /proc/sys/net/netfilter/nf_conntrack_udp_timeout 45
    w /proc/sys/net/netfilter/nf_conntrack_udp_timeout_stream 180
    w /proc/sys/net/ipv4/ip_no_pmtu_disc 0
    w /proc/sys/net/ipv6/conf/all/optimistic_dad 1
    w /proc/sys/net/ipv6/conf/default/optimistic_dad 1
    w /proc/sys/net/ipv6/conf/all/use_optimistic 1
    w /proc/sys/net/ipv6/conf/default/use_optimistic 1
    w /proc/sys/net/ipv4/tcp_frto 2
    w /proc/sys/net/ipv4/tcp_recovery 1
    w /proc/sys/net/ipv4/tcp_fastopen 3
    w /proc/sys/net/ipv4/tcp_sack 1
    w /proc/sys/net/ipv4/tcp_dsack 1
    w /proc/sys/net/ipv4/tcp_timestamps 1
    w /proc/sys/net/ipv4/tcp_window_scaling 1
    w /proc/sys/net/ipv4/tcp_slow_start_after_idle 0
    w /proc/sys/net/ipv4/tcp_ecn 2
    w /proc/sys/net/ipv4/tcp_fin_timeout 15
    w /proc/sys/net/ipv4/tcp_tw_reuse 1
    w /proc/sys/net/core/rmem_max 4194304
    w /proc/sys/net/core/wmem_max 2097152
}

ORIG_VFS_CACHE_PRESSURE="100"
ORIG_READ_AHEAD="128"
LAST_READ_AHEAD=""
apply_read_ahead() {
    ra_kb="$1"
    [ "$ra_kb" = "$LAST_READ_AHEAD" ] && return 0
    for blk in /sys/block/sd* /sys/block/dm-*; do
        [ -d "$blk/queue" ] || continue
        w "$blk/queue/read_ahead_kb" "$ra_kb"
    done
    LAST_READ_AHEAD="$ra_kb"
}

restore_stock_core_and_tcp() {
    w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus "$ORIG_CPU0_MIN"
    w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus "$ORIG_CPU6_MIN"
    w /proc/sys/net/ipv4/tcp_notsent_lowat "$ORIG_NOTSENT_LOWAT"
    w /proc/sys/net/ipv4/tcp_limit_output_bytes "$ORIG_LIMIT_OUT"
}

# Screen-off deep sleep profile: aggressive 1.5ms UFS hibern8 + batched VM writeback + 64KB read-ahead
apply_sleep_profile() {
    restore_stock_core_and_tcp
    w /sys/module/workqueue/parameters/power_efficient Y
    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 1500
    apply_read_ahead 64
    w /proc/sys/vm/vfs_cache_pressure "$ORIG_VFS_CACHE_PRESSURE"
    w /proc/sys/vm/stat_interval 60
    w /proc/sys/vm/dirty_writeback_centisecs 6000
    w /proc/sys/vm/dirty_expire_centisecs 3000
    apply_adios_tuning 20000000 2000000
    w_uclamp background cpu.uclamp.max 15
    w_uclamp system-background cpu.uclamp.max 15
    apply_daily_net_stack
    w /proc/sys/net/ipv4/tcp_low_latency 0
    w /proc/sys/net/ipv4/tcp_ecn 2
    w /proc/sys/net/ipv4/tcp_autocorking 1
    set_wifi_powersave on
    apply_touch_controls daily
}

# Screen-on Daily profile: hands top-app/walt/core_ctl back to Qualcomm Perf HAL / ADPF / LTPO
apply_daily_profile() {
    net_override="$1"
    restore_stock_core_and_tcp
    w /sys/module/workqueue/parameters/power_efficient Y
    [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 5000
    apply_read_ahead 128
    w /proc/sys/vm/vfs_cache_pressure "$ORIG_VFS_CACHE_PRESSURE"
    w /proc/sys/vm/stat_interval 30
    w /proc/sys/vm/dirty_writeback_centisecs 1500
    w /proc/sys/vm/dirty_expire_centisecs 3000
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"
    apply_adios_tuning 20000000 2000000
    w_uclamp background cpu.uclamp.max 30
    w_uclamp system-background cpu.uclamp.max 30

    case "$net_override" in
        weak_signal) apply_net_stack fq_codel "$WEAK_ALGO" ;;
        crowded)     apply_net_stack cake "$BBR_ALGO" ;;
        *)           apply_daily_net_stack ;;
    esac
    apply_cht_sysctls
    w /proc/sys/net/ipv4/tcp_ecn 2
    w /proc/sys/net/ipv4/tcp_autocorking 1
    w /proc/sys/net/ipv4/tcp_low_latency 0
    if [ "$CHT_TUNE" = "1" ] && is_mobile_iface; then
        # CHT mobile anti-jitter: smaller send backlog, no cork delay
        w /proc/sys/net/ipv4/tcp_notsent_lowat 65536
        w /proc/sys/net/ipv4/tcp_autocorking 0
    fi
    # Taiwan app foreground: keep apps resident longer (finance apps: network only)
    if [ "$TW_FLAG" = "app" ] && [ "$TW_APP_OPT" = "1" ]; then
        w /sys/kernel/mm/lru_gen/min_ttl_ms 2000
    fi
    set_wifi_powersave on
    apply_touch_controls daily
}

# Game profile: core tiering + >41.5C thermal step-down + fast asset loading (512KB RA / VFS 60 / h8 50ms) + ADIOS 8ms/1ms + Wi-Fi zero-sleep
apply_game_profile() {
    game_tier="$1"
    temp_deci="$2"
    net_override="$3"

    apply_read_ahead 512
    w /proc/sys/vm/vfs_cache_pressure 60
    w /proc/sys/vm/stat_interval 15
    w /proc/sys/vm/dirty_writeback_centisecs 1500
    w /proc/sys/vm/dirty_expire_centisecs 3000
    w /sys/kernel/mm/lru_gen/min_ttl_ms "$MGLRU_TTL_MS"
    apply_adios_tuning 8000000 1000000
    w_uclamp background cpu.uclamp.max 20
    w_uclamp system-background cpu.uclamp.max 20

    if [ "$temp_deci" -ge 415 ]; then
        [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 20000
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
        THERMAL_STATE="step_down"
    elif [ "$game_tier" = "heavy" ]; then
        [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 50000
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 6
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2
        THERMAL_STATE="heavy_full"
    else
        [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 50000
        w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
        w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 1
        THERMAL_STATE="light_capped"
    fi

    case "$net_override" in
        weak_signal) apply_net_stack fq_codel "$WEAK_ALGO" ;;
        crowded)     apply_net_stack cake "$BBR_ALGO" ;;
        *)           apply_net_stack fq "$BBR_ALGO" ;;
    esac
    apply_cht_sysctls
    w /proc/sys/net/ipv4/tcp_low_latency 1
    w /proc/sys/net/ipv4/tcp_ecn 0
    w /proc/sys/net/ipv4/tcp_autocorking 0
    w /proc/sys/net/ipv4/tcp_notsent_lowat 16384
    w /proc/sys/net/ipv4/tcp_limit_output_bytes 131072
    set_wifi_powersave off
    apply_touch_controls game
}

write_status() {
    NOW="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 'unknown')"
    TEMP_DECI="$(get_batt_temp_deci)"
    TEMP_C="$((TEMP_DECI / 10)).$(( (TEMP_DECI < 0 ? -TEMP_DECI : TEMP_DECI) % 10 ))"
    BATT_CAP="$(get_batt_cap)"

    read_line "$GUARD_FILE"
    GUARD_VAL="${_rl_out:-0}"

    read_line /proc/sys/net/ipv4/tcp_congestion_control
    CUR_TCP="${_rl_out:-n/a}"
    read_line /proc/sys/net/core/default_qdisc
    CUR_QDISC="${_rl_out:-n/a}"
    read_line /proc/sys/net/core/rps_sock_flow_entries
    CUR_RFS="${_rl_out:-n/a}"
    read_line /sys/devices/system/cpu/cpuidle/current_governor
    CUR_IDLE="${_rl_out:-n/a}"
    read_line /sys/kernel/mm/lru_gen/min_ttl_ms
    CUR_MGLRU="${_rl_out:-n/a}"
    read_line /proc/sys/net/ipv4/tcp_keepalive_time
    CUR_KA="${_rl_out:-n/a}"

    CUR_H8="n/a"
    if [ -n "$UFS_DIR" ]; then
        read_line "$UFS_DIR/auto_hibern8"
        CUR_H8="${_rl_out:-n/a}"
    fi

    read_line /sys/devices/system/cpu/cpu0/core_ctl/min_cpus
    C0_MIN="${_rl_out:-n/a}"
    read_line /sys/devices/system/cpu/cpu6/core_ctl/min_cpus
    C6_MIN="${_rl_out:-n/a}"

    CUR_ACTIVE_QDISC="$CUR_QDISC"
    if [ -n "$ACTIVE_IFACE" ] && command -v tc >/dev/null 2>&1; then
        _tc_out="$(tc qdisc show dev "$ACTIVE_IFACE" 2>/dev/null | head -n 1)"
        _tc_q="$(printf '%s\n' "$_tc_out" | awk '$1 == "qdisc" && $2 != "" { print $2; exit }')"
        [ -n "$_tc_q" ] && CUR_ACTIVE_QDISC="$_tc_q"
    fi

    IO_SCHED="$(get_io_sched)"
    PSTORE_CRASH="clean"
    for pf in /sys/fs/pstore/console-ramoops-* /sys/fs/pstore/dmesg-ramoops-*; do
        if [ -s "$pf" ]; then
            PSTORE_CRASH="detected"
            break
        fi
    done

    PANEL_STR="n/a"
    if [ -n "$MI_DISP_PANEL" ]; then
        read_line "$MI_DISP_PANEL"
        PANEL_STR="${_rl_out:-n/a}"
    fi

    ZRAM_ACTIVE_ALGO="n/a"
    if [ -r /sys/block/zram0/comp_algorithm ]; then
        read_line /sys/block/zram0/comp_algorithm
        ZRAM_ACTIVE_ALGO="$(extract_active_sched "$_rl_out")"
    fi
    ZRAM_INIT_STATUS="n/a"
    if [ -r "$ZRAM_INIT_LOG" ]; then
        _zr_line="$(sed -n 's/^zram_set=//p' "$ZRAM_INIT_LOG" 2>/dev/null | head -n 1)"
        _zr_line="${_zr_line%$(printf '\r')}"
        [ -n "$_zr_line" ] && ZRAM_INIT_STATUS="$_zr_line"
    fi

    STATUS_TMP="${STATUS_FILE}.tmp"
    {
        echo "updated=$NOW"
        echo "version=2.2.0"
        echo "rom_type=$ROM_TYPE"
        echo "config_mode=$MODE"
        echo "daily_net_profile=$DAILY_NET_PROFILE"
        echo "active_profile=$CURRENT_PROFILE"
        echo "reason=$CURRENT_REASON"
        echo "screen_on=$SCREEN_ON"
        echo "fg_pkg=${CURRENT_FG:-idle}"
        echo "batt_temp_c=$TEMP_C"
        echo "batt_cap=$BATT_CAP"
        echo "thermal_state=${THERMAL_STATE:-normal}"
        echo "tcp_cong=$CUR_TCP"
        echo "bbr_algo=$BBR_ALGO"
        echo "default_qdisc=$CUR_QDISC"
        echo "active_qdisc=$CUR_ACTIVE_QDISC"
        echo "wifi_powersave=${LAST_WIFI_PS:-n/a}"
        echo "rfs_entries=$CUR_RFS"
        echo "io_sched=$IO_SCHED"
        echo "io_sched_adios=$IO_SCHED_ADIOS"
        echo "adios_read_node=$ADIOS_READ_NODE"
        echo "zram_algo=$ZRAM_ALGO"
        echo "zram_active_algo=$ZRAM_ACTIVE_ALGO"
        echo "zram_init_status=$ZRAM_INIT_STATUS"
        echo "core_min_cpus=${C0_MIN}/${C6_MIN}"
        echo "cpuidle_gov=$CUR_IDLE"
        echo "mglru_min_ttl_ms=$CUR_MGLRU"
        echo "ufs_path=${UFS_DIR:-unsupported}"
        echo "ufs_auto_hibern8=$CUR_H8"
        echo "touch_owner=${TOUCH_OWNER:-nezha_touchctl}"
        echo "mi_disp_support=$( [ -n "$MI_DISP_PARAM" ] && echo supported || echo unsupported )"
        echo "panel_info=$PANEL_STR"
        echo "hbm_throttled=${HBM_THROTTLED:-0}"
        echo "focus_ring_state=$FOCUS_RING_STATE"
        echo "charge_control=$( [ -n "$CHARGE_NODE" ] && echo "$CHARGE_NODE_TYPE" || echo unsupported )"
        echo "charge_suspended=$LAST_CHARGE_SUSPENDED"
        echo "pstore_crash=$PSTORE_CRASH"
        echo "active_iface=${ACTIVE_IFACE:-n/a}"
        echo "net_algo=${CUR_TCP}+${CUR_ACTIVE_QDISC}"
        echo "cht_tune=$CHT_TUNE"
        echo "cht_keepalive=${CUR_KA:-n/a}"
        echo "tw_app_opt=$TW_APP_OPT"
        echo "tw_flag=${TW_FLAG:-none}"
        echo "tw_doze=$DOZE_ADDED"
        echo "game_auto_bypass=$GAME_AUTO_BYPASS"
        echo "focus_ring_event=${FOCUS_RING_EVENT:-n/a}"
        echo "batt_current_ma=$(get_batt_current_ma)"
        echo "boot_guard=$GUARD_VAL"
    } > "$STATUS_TMP" && mv -f "$STATUS_TMP" "$STATUS_FILE"
}

LAST_APPLIED_PROFILE=""
LAST_APPLIED_NET_OV=""
TW_FLAG="none"

reconcile_state() {
    force_apply="${1:-0}"
    load_config "$force_apply"
    if [ "$force_apply" = "1" ] || [ "$CFG_CHANGED" = "1" ]; then
        apply_io_sched_policy
    fi

    if [ "$SCREEN_ON" = "0" ]; then
        if [ "$LAST_APPLIED_PROFILE" != "sleep" ] || [ "$force_apply" = "1" ]; then
            temp_deci="$(get_batt_temp_deci)"
            CURRENT_PROFILE="sleep"
            CURRENT_REASON="screen_off"
            TW_FLAG="none"
            apply_charge_control
            apply_display_controls "$temp_deci"
            apply_focus_ring_control "$CURRENT_FG"
            THERMAL_STATE="sleep"
            apply_sleep_profile
            LAST_APPLIED_PROFILE="sleep"
            LAST_APPLIED_NET_OV="sleep"
            write_status
        fi
        return 0
    fi

    net_ov="$NET_RESCUE"
    tw_flag="none"
    case "$MODE" in
        weak_signal|crowded)
            net_ov="$MODE"
            target="daily"
            reason="rescue_${MODE}"
            ;;
        game)
            target="game_heavy"
            reason="manual_game"
            ;;
        daily)
            target="daily"
            reason="manual_daily"
            ;;
        *)
            if is_game_turbo_active || pkg_in_list "$CURRENT_FG" "$HEAVY_GAMES_FILE"; then
                if pkg_in_list "$CURRENT_FG" "$HEAVY_GAMES_FILE"; then
                    target="game_heavy"
                    reason="heavy_game:${CURRENT_FG}"
                elif pkg_in_list "$CURRENT_FG" "$GAMES_FILE"; then
                    target="game_light"
                    reason="light_game:${CURRENT_FG}"
                else
                    target="game_light"
                    reason="game_turbo"
                fi
            elif pkg_in_list "$CURRENT_FG" "$GAMES_FILE"; then
                target="game_light"
                reason="light_game:${CURRENT_FG}"
            elif pkg_in_list "$CURRENT_FG" "$VIDEOS_FILE"; then
                target="daily"
                reason="video:${CURRENT_FG}"
            elif pkg_in_list "$CURRENT_FG" "$TW_APPS_FILE"; then
                target="daily"
                reason="tw_app:${CURRENT_FG}"
                tw_flag="app"
            elif pkg_in_list "$CURRENT_FG" "$TW_FIN_FILE"; then
                target="daily"
                reason="tw_finance:${CURRENT_FG}"
                tw_flag="fin"
            else
                target="daily"
                reason="app:${CURRENT_FG:-idle}"
            fi
            ;;
    esac

    # App-switch deduplication: when profile, net override & config are unchanged,
    # only update focus_ring_bridge and skip redundant sysfs/status.log writes!
    if [ "$force_apply" != "1" ] && [ "$CFG_CHANGED" = "0" ] && \
       [ "$target" = "$LAST_APPLIED_PROFILE" ] && [ "$net_ov" = "$LAST_APPLIED_NET_OV" ] && \
       [ "$tw_flag" = "$TW_FLAG" ]; then
        apply_focus_ring_control "$CURRENT_FG"
        return 0
    fi

    temp_deci="$(get_batt_temp_deci)"
    CURRENT_PROFILE="$target"
    CURRENT_REASON="$reason"
    TW_FLAG="$tw_flag"
    apply_charge_control
    apply_display_controls "$temp_deci"
    apply_focus_ring_control "$CURRENT_FG"
    apply_doze_whitelist
    case "$target" in
        game_heavy) apply_game_profile heavy "$temp_deci" "$net_ov" ;;
        game_light) apply_game_profile light "$temp_deci" "$net_ov" ;;
        *)
            THERMAL_STATE="normal"
            apply_daily_profile "$net_ov"
            ;;
    esac
    LAST_APPLIED_PROFILE="$target"
    LAST_APPLIED_NET_OV="$net_ov"
    write_status
}

# Lightweight TICK handler (45s):
# - Screen-off: zero wakeup when unplugged & not suspended; when plugged OR suspended always run
#   charge control (status may be "Not charging" or "Charging" at 0 mA) so auto-resume works!
handle_tick() {
    if [ "$SCREEN_ON" = "0" ]; then
        if [ "$LAST_CHARGE_SUSPENDED" = "0" ] && ! is_plugged; then
            return 0
        fi
        prev_chg="$LAST_CHARGE_SUSPENDED"
        apply_charge_control
        [ "$LAST_CHARGE_SUSPENDED" != "$prev_chg" ] && write_status
        return 0
    fi

    # Network switch (Wi-Fi <-> CHT mobile): re-apply profile on the new active iface
    new_iface="$(get_active_iface)"
    if [ "$new_iface" != "$LAST_NET_IFACE" ]; then
        reconcile_state 1
        return 0
    fi
    apply_doze_whitelist

    temp_deci="$(get_batt_temp_deci)"
    prev_hbm="$LAST_DISP_HBM"
    prev_chg="$LAST_CHARGE_SUSPENDED"
    prev_therm="$THERMAL_STATE"

    apply_charge_control
    apply_display_controls "$temp_deci"

    if [ "$CURRENT_PROFILE" = "game_heavy" ] || [ "$CURRENT_PROFILE" = "game_light" ]; then
        if [ "$temp_deci" -ge 415 ] && [ "$THERMAL_STATE" != "step_down" ]; then
            [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 20000
            w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
            w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 0
            THERMAL_STATE="step_down"
        elif [ "$temp_deci" -lt 400 ] && [ "$THERMAL_STATE" = "step_down" ]; then
            [ -n "$UFS_DIR" ] && w "$UFS_DIR/auto_hibern8" 50000
            if [ "$CURRENT_PROFILE" = "game_heavy" ]; then
                w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 6
                w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 2
                THERMAL_STATE="heavy_full"
            else
                w /sys/devices/system/cpu/cpu0/core_ctl/min_cpus 4
                w /sys/devices/system/cpu/cpu6/core_ctl/min_cpus 1
                THERMAL_STATE="light_capped"
            fi
        fi
    fi

    if [ "$LAST_DISP_HBM" != "$prev_hbm" ] || \
       [ "$LAST_CHARGE_SUSPENDED" != "$prev_chg" ] || \
       [ "$THERMAL_STATE" != "$prev_therm" ]; then
        write_status
    fi
}

# Setup named pipe (FIFO) and background producers with clean teardown
rm -f "$FIFO_PATH"
mkfifo "$FIFO_PATH"
chmod 600 "$FIFO_PATH"
exec 3<>"$FIFO_PATH"

LOGCAT_WRITER_PID=""
TICK_WRITER_PID=""

cleanup() {
    stop_ring_mapper
    charge_release
    restore_io_sched
    apply_read_ahead "$ORIG_READ_AHEAD"
    w /proc/sys/vm/vfs_cache_pressure "$ORIG_VFS_CACHE_PRESSURE"
    if [ -n "$LOGCAT_WRITER_PID" ]; then
        pkill -P "$LOGCAT_WRITER_PID" logcat 2>/dev/null || true
        kill "$LOGCAT_WRITER_PID" 2>/dev/null || true
    fi
    if [ -n "$TICK_WRITER_PID" ]; then
        pkill -P "$TICK_WRITER_PID" 2>/dev/null || true
        kill "$TICK_WRITER_PID" 2>/dev/null || true
    fi
    rm -f "$CHILD_PIDS_FILE" "$FIFO_PATH" "${STATUS_FILE}.tmp"
}
trap cleanup EXIT TERM INT

SCREEN_ON="1"
CURRENT_FG=""
CURRENT_PROFILE=""
CURRENT_REASON="boot_init"
THERMAL_STATE="normal"
TOUCH_OWNER="nezha_touchctl"
HBM_THROTTLED="0"
CFG_CHANGED="1"

load_config 1
apply_common_baseline
charge_release
reconcile_state 1

# Producer 1: auto-reconnecting logcat events writer -> FIFO
(
    while true; do
        logcat -b events -T 1 -v brief -s wm_set_resumed_activity screen_toggled 2>/dev/null >&3
        sleep 2
    done
) >/dev/null 2>&1 &
LOGCAT_WRITER_PID=$!

# Producer 2: 45-second lightweight heartbeat -> FIFO
(
    while true; do
        sleep 45
        printf 'TICK\n' >&3 2>/dev/null || exit 0
    done
) >/dev/null 2>&1 &
TICK_WRITER_PID=$!

printf '%s\n%s\n' "$LOGCAT_WRITER_PID" "$TICK_WRITER_PID" > "$CHILD_PIDS_FILE"

# Main zero-polling blocking event loop reading directly from FD 3
while IFS= read -r line <&3; do
    case "$line" in
        RELOAD)
            reconcile_state 1
            ;;
        TICK)
            handle_tick
            ;;
        *screen_toggled*)
            val="${line##*screen_toggled: }"
            val="$(printf '%s' "$val" | tr -dc '0-9')"
            if [ "$val" = "0" ]; then
                SCREEN_ON="0"
            else
                SCREEN_ON="1"
            fi
            reconcile_state 1
            ;;
        *wm_set_resumed_activity*)
            pkg="$(printf '%s' "$line" | sed -n 's/.*\[\([0-9a-fA-F]*,\)\{1,4\}\([a-zA-Z0-9_.]*\)\/.*/\2/p')"
            if [ -n "$pkg" ] && [ "$pkg" != "$CURRENT_FG" ]; then
                CURRENT_FG="$pkg"
                reconcile_state 0
            fi
            ;;
    esac
done
